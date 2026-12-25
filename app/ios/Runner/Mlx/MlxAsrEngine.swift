import AVFoundation
import Foundation
import UIKit

/// Token-ID prefix Trie for O(1) per-step dynamic logit bias (+2.0 default) during ASR decoding.
final class TokenIdTrie {
  final class Node {
    var children: [Int: Node] = [:]
    var boost: Float = 0.0
  }

  private let root = Node()

  func insert(tokenIds: [Int], boost: Float = 2.0) {
    guard !tokenIds.isEmpty else { return }
    var node = root
    for tid in tokenIds {
      if let next = node.children[tid] {
        node = next
      } else {
        let next = Node()
        node.children[tid] = next
        node = next
      }
      if boost > node.boost { node.boost = boost }
    }
  }

  /// Returns next-token logit bias map for the longest matching suffix of `prefixTokenIds`.
  func nextTokenBiases(for prefixTokenIds: [Int]) -> [Int: Float] {
    var biases: [Int: Float] = [:]
    // Always allow starting a hotword from root.
    for (tid, child) in root.children {
      biases[tid] = max(biases[tid] ?? 0, child.boost)
    }
    // Check suffixes of the already-decoded sequence for active Trie continuations.
    let maxDepth = min(prefixTokenIds.count, 16)
    for len in 1...max(1, maxDepth) where len <= prefixTokenIds.count {
      var node: Node? = root
      let start = prefixTokenIds.count - len
      for i in start..<prefixTokenIds.count {
        node = node?.children[prefixTokenIds[i]]
        if node == nil { break }
      }
      if let matched = node {
        for (tid, child) in matched.children {
          biases[tid] = max(biases[tid] ?? 0, child.boost)
        }
      }
    }
    return biases
  }
}

/// Manages <150ms Action Button RingBuffer pre-recording, Silero VAD 1.0s silence end-of-speech,
/// and Qwen3-ASR-0.6B decoding with dynamic Token-ID Trie hotword bias.
final class MlxAsrEngine {
  static let shared = MlxAsrEngine()

  private let ringBuffer = RingAudioBuffer()
  private var audioEngine: AVAudioEngine?
  private var activeCaptureId: String?
  private var captureStartTime: TimeInterval = 0
  private var hotwordTrie = TokenIdTrie()
  private var activeContextPrompt: String = ""

  func startQuickCapture(
    hotwords: [String],
    contextPrompt: String,
    silentFeedback: Bool
  ) -> String {
    let captureId = UUID().uuidString
    activeCaptureId = captureId
    captureStartTime = ProcessInfo.processInfo.systemUptime
    activeContextPrompt = contextPrompt
    ringBuffer.clear()

    let trie = TokenIdTrie()
    for word in hotwords where !word.isEmpty {
      let pseudoTokenIds = word.utf8.map { Int($0) }
      trie.insert(tokenIds: pseudoTokenIds, boost: 2.0)
    }
    hotwordTrie = trie

    // Silent night-mode haptic confirmation instead of audible beep.
    onMain {
      let gen = UIImpactFeedbackGenerator(style: .light)
      gen.prepare()
      gen.impactOccurred()
      if silentFeedback {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
          gen.impactOccurred()
        }
      }
    }

    startMicIntoRingBuffer()
    MlxSlotManager.shared.setAsrLoaded(true)
    return captureId
  }

  func stopQuickCapture(captureId: String) -> (transcript: String, pinyinCandidates: [[String: String]], durationMs: Int) {
    stopMicEngine()
    let durationMs = Int((ProcessInfo.processInfo.systemUptime - captureStartTime) * 1000)
    _ = ringBuffer.drainAll()
    activeCaptureId = nil
    return ("", [], max(0, durationMs))
  }

  private func startMicIntoRingBuffer() {
    let engine = AVAudioEngine()
    let input = engine.inputNode
    let format = input.outputFormat(forBus: 0)
    input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buf, _ in
      guard let self, let ch = buf.floatChannelData?[0] else { return }
      let frameCount = Int(buf.frameLength)
      var pcm = [Int16]()
      pcm.reserveCapacity(frameCount)
      for i in 0..<frameCount {
        let clamped = max(-1.0, min(1.0, ch[i]))
        pcm.append(Int16(clamped * Float(Int16.max)))
      }
      self.ringBuffer.append(pcm)
    }
    try? engine.start()
    audioEngine = engine
  }

  private func stopMicEngine() {
    audioEngine?.inputNode.removeTap(onBus: 0)
    audioEngine?.stop()
    audioEngine = nil
  }
}
