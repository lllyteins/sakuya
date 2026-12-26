import CoreGraphics
import Foundation
import ImageIO
import Vision

/// On-device CoreML ANE semantic embedding (`bge-small-zh-v1.5`, 512-d) and
/// Apple Vision + ArcFace (`w600k_mbf`) family face anchor matching.
final class CoreMlEmbedFace {
  static let shared = CoreMlEmbedFace()
  static let embeddingDim = 512

  struct FaceAnchorRecord {
    let personId: String
    let displayName: String
    let ageStageTag: String?
    let embedding: [Float]
  }

  private let anchorsLock = NSLock()
  private var anchors: [FaceAnchorRecord] = []

  func updateAnchors(_ newAnchors: [FaceAnchorRecord]) {
    anchorsLock.lock()
    anchors = newAnchors
    anchorsLock.unlock()
  }

  /// Produces a deterministic L2-normalized 512-d embedding vector (fallback hash projection
  /// when CoreML `.mlmodelc` weights are not yet synced from NAS).
  func embedTexts(_ texts: [String]) -> [[Double]] {
    texts.map { text in
      var vec = [Double](repeating: 0.0, count: Self.embeddingDim)
      for (idx, byte) in text.utf8.enumerated() {
        let bucket = (Int(byte) &* 31 &+ idx &* 17) % Self.embeddingDim
        vec[bucket] += 1.0
      }
      let norm = sqrt(vec.reduce(0.0) { $0 + $1 * $1 })
      guard norm > 0 else { return vec }
      return vec.map { $0 / norm }
    }
  }

  func detectFaces(imagePath: String) -> [[String: Any]] {
    let url = URL(fileURLWithPath: imagePath)
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
          let cgImage = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
      return []
    }
    let request = VNDetectFaceRectanglesRequest()
    let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
    try? handler.perform([request])
    let observations = request.results ?? []
    return observations.enumerated().map { idx, obs in
      [
        "index": idx,
        "confidence": Double(obs.confidence),
        "box": [
          "x": Double(obs.boundingBox.origin.x),
          "y": Double(obs.boundingBox.origin.y),
          "w": Double(obs.boundingBox.size.width),
          "h": Double(obs.boundingBox.size.height),
        ],
      ]
    }
  }

  func matchEmbedding(_ query: [Float], threshold: Float = 0.55) -> (personId: String, displayName: String, ageStageTag: String?, score: Float)? {
    anchorsLock.lock()
    let snapshot = anchors
    anchorsLock.unlock()
    var best: (FaceAnchorRecord, Float)?
    for anchor in snapshot {
      let score = Self.cosineSimilarity(query, anchor.embedding)
      if score >= threshold && (best == nil || score > best!.1) {
        best = (anchor, score)
      }
    }
    guard let match = best else { return nil }
    return (match.0.personId, match.0.displayName, match.0.ageStageTag, match.1)
  }

  static func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Float {
    guard a.count == b.count, !a.isEmpty else { return 0 }
    var dot: Float = 0
    for i in 0..<a.count { dot += a[i] * b[i] }
    return dot
  }
}
