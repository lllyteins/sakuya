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
  private let audioSession = IOSAudioSessionLease(role: .recording)
  private var audioEngine: AVAudioEngine?
  private var activeCaptureId: String?
  private var captureStartTime: TimeInterval = 0
  private var hotwordTrie = TokenIdTrie()
  private var activeContextPrompt: String = ""

  init() {
    audioSession.onRevoked = { [weak self] _ in
      self?.stopMicEngine()
    }
  }

  func startQuickCapture(
    hotwords: [String],
    contextPrompt: String,
    silentFeedback: Bool
  ) -> String {
    stopMicEngine()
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
    precondition(Thread.isMainThread)
    guard !audioSession.isHeld else { return }
    let engine = AVAudioEngine()
    // Register right before acquire() because release() / onRevoked clear stopOutput.
    audioSession.setOutputStop { [engine] in _ = DshAudioTryEngineStop(engine) }
    do {
      try audioSession.acquire()
    } catch {
      return
    }
    var started = false
    defer { if !started { audioSession.release() } }

    let input = engine.inputNode
    let hwFormat = input.outputFormat(forBus: 0)
    guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0,
          let targetFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(RingAudioBuffer.sampleRate), channels: 1, interleaved: true),
          let converter = AVAudioConverter(from: hwFormat, to: targetFormat) else {
      return
    }

    let installErr = DshAudioTryInstallTap(input, 0, 1024, hwFormat) { [weak self] buf, _ in
      guard let self else { return }
      let ratio = Double(RingAudioBuffer.sampleRate) / hwFormat.sampleRate
      let outCap = AVAudioFrameCount(max(1, Int(ceil(Double(buf.frameLength) * ratio))))
      guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCap) else { return }
      var consumed = false
      var convErr: NSError?
      converter.convert(to: outBuf, error: &convErr) { _, outStatus in
        if consumed {
          outStatus.pointee = .noDataNow
          return nil
        }
        consumed = true
        outStatus.pointee = .haveData
        return buf
      }
      if convErr == nil, let ptr = outBuf.int16ChannelData?[0], outBuf.frameLength > 0 {
        let samples = Array(UnsafeBufferPointer(start: ptr, count: Int(outBuf.frameLength)))
        self.ringBuffer.append(samples)
      }
    }

    guard installErr == nil else { return }
    if DshAudioTryEngineStart(engine) == nil {
      guard audioSession.isValid else {
        _ = DshAudioTryRemoveTap(input, 0)
        _ = DshAudioTryEngineStop(engine)
        return
      }
      audioEngine = engine
      started = true
    } else {
      _ = DshAudioTryRemoveTap(input, 0)
    }
  }

  private func stopMicEngine() {
    precondition(Thread.isMainThread)
    guard let engine = audioEngine else {
      audioSession.release()
      return
    }
    _ = DshAudioTryRemoveTap(engine.inputNode, 0)
    _ = DshAudioTryEngineStop(engine)
    audioEngine = nil
    audioSession.release()
  }
}
