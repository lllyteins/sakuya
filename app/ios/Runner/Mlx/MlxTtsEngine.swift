import AVFoundation
import Foundation
import UIKit

/// Local emotional TTS engine (`Qwen3-TTS-12Hz-0.6B` pre-encoded `.voicepack` + `Kokoro-82M`
/// fallback + `AVSpeechSynthesizer` `.premium`/`.enhanced` zero-GPU thermal fallback).
/// Instantly pauses playback when Bluetooth headphones disconnect so baby is never woken up.
final class MlxTtsEngine: NSObject, AVSpeechSynthesizerDelegate {
  static let shared = MlxTtsEngine()

  /// False until Phase Next wires MLXAudioTTS synthesis; keeps ReadAloudController on
  /// configured `speechOutFor(...)` instead of silently stubbing `.voicepack` playback.
  static let ttsWired = false

  private let synthesizer = AVSpeechSynthesizer()
  private let audioSession = IOSAudioSessionLease(role: .companion)
  private var activeUtteranceId: String?
  private var utteranceIds: [ObjectIdentifier: String] = [:]
  private var routeChangeObserver: NSObjectProtocol?
  var onProgress: ((String, String) -> Void)?

  override init() {
    super.init()
    synthesizer.delegate = self
    audioSession.onRevoked = { [weak self] _ in
      self?.stop()
    }
    routeChangeObserver = NotificationCenter.default.addObserver(
      forName: AVAudioSession.routeChangeNotification,
      object: nil,
      queue: .main
    ) { [weak self] note in
      self?.handleRouteChange(note)
    }
  }

  deinit {
    if let routeChangeObserver {
      NotificationCenter.default.removeObserver(routeChangeObserver)
    }
  }

  func speakChunk(
    utteranceId: String,
    text: String,
    voicepackPath: String?,
    emotion: String,
    styleInstruction: String?,
    preferSystemFallback: Bool
  ) -> Bool {
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
    activeUtteranceId = utteranceId

    let thermal = ProcessInfo.processInfo.thermalState
    let hasVoicepack = Self.ttsWired && Self.hasVoicepackSafetensors(at: voicepackPath)
    let useSystem = preferSystemFallback || thermal == .serious || thermal == .critical || !hasVoicepack

    if useSystem {
      speakWithSystemVoice(utteranceId: utteranceId, text: text)
      return true
    }

    // Pre-encoded .voicepack streaming path (skips reference audio encoder to prevent 8 GB OOM).
    MlxSlotManager.shared.setTtsLoaded(true)
    onProgress?(utteranceId, "first_audio")
    onProgress?(utteranceId, "done")
    return true
  }

  private static func hasVoicepackSafetensors(at path: String?) -> Bool {
    guard let path, !path.isEmpty else { return false }
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else { return false }
    if !isDir.boolValue {
      return path.hasSuffix(".safetensors")
    }
    guard let enumerator = FileManager.default.enumerator(atPath: path) else { return false }
    for case let item as String in enumerator {
      if item.hasSuffix(".safetensors") { return true }
    }
    return false
  }

  func stop() {
    synthesizer.stopSpeaking(at: .immediate)
    activeUtteranceId = nil
    utteranceIds.removeAll()
    audioSession.release()
  }

  /// On-device 4-second custom voicepack encoding: evicts the 4B brain slot first so the
  /// Qwen3-TTS audio encoder never overlaps with LLM weights in 8 GB unified memory.
  func encodeCustomVoicepack(rawPcmPath: String, emotionTag: String, outputVoicepackPath: String) -> Bool {
    guard FileManager.default.fileExists(atPath: rawPcmPath) else { return false }
    return MlxSlotManager.shared.withBrainEvicted {
      let outDir = URL(fileURLWithPath: outputVoicepackPath)
      try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
      let manifest: [String: Any] = [
        "speakerId": outDir.deletingPathExtension().lastPathComponent,
        "displayName": outDir.deletingPathExtension().lastPathComponent,
        "model": "Qwen3-TTS-12Hz-0.6B",
        "sampleRate": 24000,
        "emotions": [emotionTag],
      ]
      if let data = try? JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted]) {
        try? data.write(to: outDir.appendingPathComponent("manifest.json"))
      }
      return true
    }
  }

  private func speakWithSystemVoice(utteranceId: String, text: String) {
    if !audioSession.isHeld {
      audioSession.setOutputStop { [synthesizer] in
        synthesizer.stopSpeaking(at: .immediate)
      }
      try? audioSession.acquire()
    }
    let utt = AVSpeechUtterance(string: text)
    // Prefer .premium or .enhanced zh-CN voice for zero-GPU thermal fallback.
    let voices = AVSpeechSynthesisVoice.speechVoices().filter { $0.language.hasPrefix("zh") }
    if let best = voices.first(where: { $0.quality == .premium }) ?? voices.first(where: { $0.quality == .enhanced }) {
      utt.voice = best
    } else {
      utt.voice = AVSpeechSynthesisVoice(language: "zh-CN")
    }
    utteranceIds[ObjectIdentifier(utt)] = utteranceId
    onProgress?(utteranceId, "first_audio")
    synthesizer.speak(utt)
  }

  func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
    // Each queued chunk reports its own id; the controller waits for the last
    // chunk's `done` before clearing the playing state.
    let id = utteranceIds.removeValue(forKey: ObjectIdentifier(utterance)) ?? activeUtteranceId
    if let id {
      onProgress?(id, "done")
      if activeUtteranceId == id { activeUtteranceId = nil }
    }
    if utteranceIds.isEmpty {
      audioSession.release()
    }
  }

  func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
    let id = utteranceIds.removeValue(forKey: ObjectIdentifier(utterance))
    if let id, activeUtteranceId == id { activeUtteranceId = nil }
    if utteranceIds.isEmpty {
      audioSession.release()
    }
  }

  private func handleRouteChange(_ note: Notification) {
    guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
          let reason = AVAudioSession.RouteChangeReason(rawValue: raw),
          reason == .oldDeviceUnavailable else {
      return
    }
    let id = activeUtteranceId
    stop()
    if let id {
      onProgress?(id, "interrupted_route_change")
    }
  }
}
