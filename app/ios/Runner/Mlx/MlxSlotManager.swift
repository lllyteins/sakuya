import Foundation
import UIKit
#if canImport(MLX)
import MLX
#endif
#if canImport(MLXLLM) && canImport(MLXLMCommon)
import MLXLLM
import MLXLMCommon
#endif
#if canImport(Tokenizers)
import Tokenizers
#endif

enum BrainSlot: String, CaseIterable {
  case none = "none"
  case qwen35_4b = "qwen35_4b"
  case gemma4_e2b = "gemma4_e2b"
  case flux2_klein = "flux2_klein"

  /// Approximate resident footprint in MB on 8 GB A18/A18 Pro.
  var estimatedMb: Int {
    switch self {
    case .none: return 0
    case .qwen35_4b: return 2500
    // Post-MLXLLM.Gemma4Model.sanitize(weights:) footprint (strips 946 MB vision+audio towers;
    // 1.03 GB dense decoder + 226 MB embed_tokens + mmap-paged 1.34 GB PLE lookup table).
    case .gemma4_e2b: return 2600
    case .flux2_klein: return 2900
    }
  }
}

enum MlxGenerationError: LocalizedError {
  case unsupportedBuild
  case modelNotLoaded
  case gpuSuspended
  case loadFailed(String)

  var errorDescription: String? {
    switch self {
    case .unsupportedBuild:
      return "MLXLLM inference is not linked in this build"
    case .modelNotLoaded:
      return "No on-device MLX model is currently loaded"
    case .gpuSuspended:
      return "On-device GPU execution is suspended in background"
    case .loadFailed(let msg):
      return msg
    }
  }
}

/// Exclusive 8 GB unified-memory slot state machine with crash-loop circuit breaker (`loading_guard`),
/// real `MLXLLM.LLMModelFactory` container ownership, and 25-second background eviction.
final class MlxSlotManager {
  static let shared = MlxSlotManager()
  static let loadingGuardKey = "familypocket.mlx.loading_guard"
  static let backgroundEvictionDelay: TimeInterval = 25.0

  /// True when this binary links `MLX` + `MLXLLM` + `MLXLMCommon` + `Tokenizers` and can load real weights.
  static var inferenceSupported: Bool {
    #if canImport(MLX) && canImport(MLXLLM) && canImport(MLXLMCommon) && canImport(Tokenizers)
    return true
    #else
    return false
    #endif
  }

  private let queue = DispatchQueue(label: "app.familypocket.mlx.slot")
  private let defaults: UserDefaults

  private(set) var activeSlot: BrainSlot = .none
  private(set) var activeModelPath: String?
  private(set) var asrLoaded: Bool = false
  private(set) var ttsLoaded: Bool = false
  private(set) var safeModeTripped: String?
  private(set) var cacheLimitBytes: Int = 512 * 1024 * 1024
  private var gpuExecutionAllowed: Bool = true

  #if canImport(MLX) && canImport(MLXLLM) && canImport(MLXLMCommon)
  private var loadedContainer: ModelContainer?
  #endif

  /// Optional test-only loader seam. Always `nil` in production so nonexistent paths fail loudly.
  var testLoadHandler: ((BrainSlot, String) -> Bool)?

  private var backgroundTimer: DispatchWorkItem?
  private var backgroundTaskId: UIBackgroundTaskIdentifier = .invalid
  private var inFlightGeneration: Task<Void, Never>?
  var onSlotEvicted: ((String) -> Void)?

  var isGpuExecutionAllowed: Bool {
    queue.sync { gpuExecutionAllowed }
  }

  var hasLoadedModel: Bool {
    queue.sync {
      #if canImport(MLX) && canImport(MLXLLM) && canImport(MLXLMCommon)
      return activeSlot != .none && (loadedContainer != nil || testLoadHandler != nil)
      #else
      return activeSlot != .none && testLoadHandler != nil
      #endif
    }
  }

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    if let stuckSlot = defaults.string(forKey: Self.loadingGuardKey), !stuckSlot.isEmpty {
      // Previous launch crashed mid-load: trip Safe Mode and skip local weight auto-load.
      safeModeTripped = stuckSlot
      defaults.removeObject(forKey: Self.loadingGuardKey)
      defaults.synchronize()
    }
    observeLifecycle()
  }

  private func observeLifecycle() {
    let center = NotificationCenter.default
    center.addObserver(self, selector: #selector(handleWillResignActive), name: UIApplication.willResignActiveNotification, object: nil)
    center.addObserver(self, selector: #selector(handleDidBecomeActive), name: UIApplication.didBecomeActiveNotification, object: nil)
    center.addObserver(self, selector: #selector(handleDidEnterBackground), name: UIApplication.didEnterBackgroundNotification, object: nil)
    center.addObserver(self, selector: #selector(handleWillEnterForeground), name: UIApplication.willEnterForegroundNotification, object: nil)
    center.addObserver(self, selector: #selector(handleMemoryWarning), name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
  }

  func resetSafeMode() {
    queue.sync { safeModeTripped = nil }
  }

  /// Deterministic slot-mutex memory estimate (MB) used by unit tests and pre-load checks.
  func estimatedFootprintMb() -> Int {
    queue.sync {
      activeSlot.estimatedMb + (asrLoaded ? 675 : 0) + (ttsLoaded ? 480 : 0)
    }
  }

  /// Returns actual process physical memory footprint (MB) via Mach `task_vm_info`,
  /// falling back to the active slot estimate if unavailable.
  func currentFootprintMb() -> Int {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size) / 4
    let kr = withUnsafeMutablePointer(to: &info) {
      $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
      }
    }
    if kr == KERN_SUCCESS && info.phys_footprint > 0 {
      return Int(info.phys_footprint / (1024 * 1024))
    }
    return estimatedFootprintMb()
  }

  func registerInFlightTask(_ task: Task<Void, Never>) {
    queue.sync {
      inFlightGeneration?.cancel()
      inFlightGeneration = task
    }
  }

  func cancelInFlight() {
    queue.sync {
      inFlightGeneration?.cancel()
      inFlightGeneration = nil
    }
  }

  /// Switches the exclusive brain slot, always evicting the previous slot, draining GPU,
  /// clearing cache, and loading the real `MLXLLM` container from [modelPath] on disk.
  func switchBrainSlot(to target: BrainSlot, modelPath: String?) -> (ok: Bool, loadMs: Int) {
    let start = ProcessInfo.processInfo.systemUptime
    return queue.sync { () -> (ok: Bool, loadMs: Int) in
      if target != .none, let tripped = safeModeTripped, tripped == target.rawValue {
        return (false, 0)
      }
      if activeSlot == target && activeModelPath == modelPath && (target == .none || hasLoadedModelLocked()) {
        return (true, 0)
      }

      // Evict previous slot before allocating next weights to guarantee zero overlap in 8 GB RAM.
      evictCurrentLocked()

      if target == .none {
        let elapsed = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
        return (true, elapsed)
      }

      guard gpuExecutionAllowed else {
        return (false, 0)
      }
      guard let path = modelPath?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty else {
        return (false, 0)
      }

      // Test seam for unit tests without gigabyte weights on disk.
      if let testLoader = testLoadHandler {
        guard testLoader(target, path) else {
          return (false, Int((ProcessInfo.processInfo.systemUptime - start) * 1000))
        }
        applyCacheLimitForSlotLocked(target)
        activeSlot = target
        activeModelPath = path
        return (true, Int((ProcessInfo.processInfo.systemUptime - start) * 1000))
      }

      var isDir: ObjCBool = false
      guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
        return (false, Int((ProcessInfo.processInfo.systemUptime - start) * 1000))
      }

      // Set loading_guard before weight mmap/load; cleared on normal completion or caught failure.
      defaults.set(target.rawValue, forKey: Self.loadingGuardKey)
      defaults.synchronize()

      applyCacheLimitForSlotLocked(target)

      #if canImport(MLX) && canImport(MLXLLM) && canImport(MLXLMCommon) && canImport(Tokenizers)
      var loadSuccess = false
      if target == .qwen35_4b || target == .gemma4_e2b {
        let sem = DispatchSemaphore(value: 0)
        var loaded: ModelContainer?
        let modelDir = URL(fileURLWithPath: path, isDirectory: true)
        Task.detached(priority: .userInitiated) {
          defer { sem.signal() }
          do {
            // Strictly use LLMModelFactory.shared (spec §7.1): strips 946 MB vision+audio towers on Gemma 4 E2B.
            // Offline local-directory load via LocalTransformersTokenizerLoader (mlx-swift-lm 3.33.0 API).
            loaded = try await LLMModelFactory.shared.loadContainer(
              from: modelDir,
              using: LocalTransformersTokenizerLoader()
            )
          } catch {
            loaded = nil
          }
        }
        sem.wait()
        if let container = loaded {
          loadedContainer = container
          activeSlot = target
          activeModelPath = path
          loadSuccess = true
        }
      }
      defaults.removeObject(forKey: Self.loadingGuardKey)
      defaults.synchronize()
      if !loadSuccess {
        clearGpuCacheLocked()
      }
      let elapsed = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
      return (loadSuccess, elapsed)
      #else
      defaults.removeObject(forKey: Self.loadingGuardKey)
      defaults.synchronize()
      let elapsed = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
      return (false, elapsed)
      #endif
    }
  }

  /// Runs real streaming chat generation against the currently loaded `ModelContainer`.
  func generateChat(
    messages: [[String: any Sendable]],
    tools: [[String: any Sendable]]?,
    maxTokens: Int,
    temperature: Double,
    onChunk: @escaping @Sendable (String) -> Void
  ) async throws -> (text: String, finishReason: String, toolCalls: [[String: Any]]) {
    #if canImport(MLX) && canImport(MLXLLM) && canImport(MLXLMCommon)
    let container: ModelContainer? = queue.sync {
      guard gpuExecutionAllowed else { return nil }
      return loadedContainer
    }
    guard isGpuExecutionAllowed else {
      throw MlxGenerationError.gpuSuspended
    }
    guard let container else {
      throw MlxGenerationError.modelNotLoaded
    }

    let clampedMax = max(16, min(maxTokens, 2048))
    let params = GenerateParameters(
      maxTokens: clampedMax,
      temperature: Float(max(0.0, min(temperature, 2.0))),
      prefillStepSize: 512
    )

    return try await container.perform { context in
      let userInput = UserInput(messages: messages, tools: tools)
      let lmInput = try await context.processor.prepare(input: userInput)
      let stream = try MLXLMCommon.generate(
        input: lmInput,
        parameters: params,
        context: context,
        tools: tools
      )

      var fullText = ""
      var recentTokens: [String] = []
      var toolCalls: [[String: Any]] = []
      var finishReason = "stop"

      genLoop: for await item in stream {
        if Task.isCancelled || !self.isGpuExecutionAllowed {
          finishReason = "stop"
          break genLoop
        }
        switch item {
        case .chunk(let piece):
          if piece.isEmpty { continue }
          fullText += piece
          recentTokens.append(piece)
          if recentTokens.count > 64 {
            recentTokens.removeFirst(recentTokens.count - 64)
          }
          onChunk(piece)
          if MlxLoopbackServer.hasRepetitionLoop(recentTokens) {
            finishReason = "stop"
            break genLoop
          }
        case .toolCall(let call):
          let args = call.function.arguments.mapValues { $0.anyValue }
          toolCalls.append([
            "id": call.id ?? "call_\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12))",
            "name": call.function.name,
            "arguments": args,
          ])
        case .reasoning(_), .info(_), .rejectedToolCall(_), .steering(_):
          break
        }
      }

      if !toolCalls.isEmpty {
        finishReason = "tool_calls"
      }
      return (fullText, finishReason, toolCalls)
    }
    #else
    throw MlxGenerationError.unsupportedBuild
    #endif
  }

  /// Temporarily evicts the 4B brain slot while running a memory-sensitive stage (e.g. 4s voicepack encode).
  func withBrainEvicted<T>(_ body: () throws -> T) rethrows -> T {
    let previous = queue.sync { (activeSlot, activeModelPath) }
    _ = switchBrainSlot(to: .none, modelPath: nil)
    defer {
      if previous.0 != .none && isGpuExecutionAllowed {
        _ = switchBrainSlot(to: previous.0, modelPath: previous.1)
      }
    }
    return try body()
  }

  func setAsrLoaded(_ loaded: Bool) {
    queue.sync { asrLoaded = loaded }
  }

  func setTtsLoaded(_ loaded: Bool) {
    queue.sync { ttsLoaded = loaded }
  }

  func setCacheLimit(_ bytes: Int) {
    queue.sync { setCacheLimitLocked(bytes) }
  }

  private func hasLoadedModelLocked() -> Bool {
    #if canImport(MLX) && canImport(MLXLLM) && canImport(MLXLMCommon)
    return loadedContainer != nil || testLoadHandler != nil
    #else
    return testLoadHandler != nil
    #endif
  }

  private func evictCurrentLocked() {
    inFlightGeneration?.cancel()
    inFlightGeneration = nil
    #if canImport(MLX)
    if gpuExecutionAllowed {
      MLX.Stream.gpu.synchronize()
    }
    #endif
    #if canImport(MLX) && canImport(MLXLLM) && canImport(MLXLMCommon)
    loadedContainer = nil
    #endif
    activeSlot = .none
    activeModelPath = nil
    clearGpuCacheLocked()
  }

  private func applyCacheLimitForSlotLocked(_ target: BrainSlot) {
    let limit: Int
    switch target {
    case .flux2_klein:
      limit = 32 * 1024 * 1024
    case .gemma4_e2b:
      // Tighter 256 MB Metal buffer pool leaves unified RAM headroom for mmap-paged 1.34 GB PLE rows.
      limit = 256 * 1024 * 1024
    case .qwen35_4b, .none:
      limit = 512 * 1024 * 1024
    }
    setCacheLimitLocked(limit)
  }

  private func setCacheLimitLocked(_ bytes: Int) {
    cacheLimitBytes = bytes
    #if canImport(MLX)
    MLX.Memory.cacheLimit = bytes
    #endif
  }

  private func clearGpuCacheLocked() {
    #if canImport(MLX)
    MLX.Memory.clearCache()
    #endif
  }

  /// Spec-4: Must halt new GPU submissions and drain active Metal command buffers in
  /// `willResignActive` BEFORE iOS enters `didEnterBackground` (otherwise Metal SIGABRT).
  @objc func handleWillResignActive() {
    queue.sync {
      gpuExecutionAllowed = false
      inFlightGeneration?.cancel()
      inFlightGeneration = nil
      #if canImport(MLX)
      MLX.Stream.gpu.synchronize()
      #endif
    }
  }

  @objc func handleDidBecomeActive() {
    queue.sync {
      gpuExecutionAllowed = true
    }
  }

  /// Spec-4: Uses `beginBackgroundTask` so iOS does not freeze the process before eviction,
  /// and performs pure-CPU weight release (no Metal GPU kernels) at 25s or expiration.
  @objc private func handleDidEnterBackground() {
    let evictedHandler: ((String) -> Void)? = queue.sync {
      backgroundTimer?.cancel()
      endBackgroundTaskLocked()
      return onSlotEvicted
    }
    let taskId = UIApplication.shared.beginBackgroundTask(withName: "FamilyPocketMlxUnload") { [weak self] in
      self?.evictForBackground(reason: "background_expiration")
    }
    let work = DispatchWorkItem { [weak self] in
      self?.evictForBackground(reason: "background_25s")
    }
    queue.sync {
      backgroundTaskId = taskId
      backgroundTimer = work
    }
    _ = evictedHandler
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.backgroundEvictionDelay, execute: work)
  }

  private func evictForBackground(reason: String) {
    let callback: ((String) -> Void)? = queue.sync {
      inFlightGeneration?.cancel()
      inFlightGeneration = nil
      #if canImport(MLX) && canImport(MLXLLM) && canImport(MLXLMCommon)
      loadedContainer = nil
      #endif
      activeSlot = .none
      activeModelPath = nil
      asrLoaded = false
      ttsLoaded = false
      // Pure CPU cache reference release only; Metal command buffers were already drained in willResignActive.
      clearGpuCacheLocked()
      backgroundTimer?.cancel()
      backgroundTimer = nil
      endBackgroundTaskLocked()
      return onSlotEvicted
    }
    callback?(reason)
  }

  private func endBackgroundTaskLocked() {
    if backgroundTaskId != .invalid {
      let id = backgroundTaskId
      backgroundTaskId = .invalid
      DispatchQueue.main.async {
        UIApplication.shared.endBackgroundTask(id)
      }
    }
  }

  @objc private func handleWillEnterForeground() {
    queue.sync {
      backgroundTimer?.cancel()
      backgroundTimer = nil
      endBackgroundTaskLocked()
      gpuExecutionAllowed = true
    }
  }

  /// Immediately cancels in-flight work, drains GPU if foregrounded, releases all loaded
  /// weights/auxiliary flags, and invokes `onSlotEvicted(reason)` outside the slot lock.
  func evictAll(reason: String) {
    let callback: ((String) -> Void)? = queue.sync {
      backgroundTimer?.cancel()
      backgroundTimer = nil
      endBackgroundTaskLocked()
      evictCurrentLocked()
      asrLoaded = false
      ttsLoaded = false
      return onSlotEvicted
    }
    callback?(reason)
  }

  @objc private func handleMemoryWarning() {
    evictAll(reason: "memory_warning")
  }
}

#if canImport(MLX) && canImport(MLXLLM) && canImport(MLXLMCommon) && canImport(Tokenizers)
/// Offline local-directory tokenizer loader bridging `swift-transformers` `Tokenizers`
/// to `MLXLMCommon.TokenizerLoader` (mlx-swift-lm 3.33.0) without Swift macros or Hub network access.
private struct LocalTransformersTokenizerLoader: MLXLMCommon.TokenizerLoader {
  func load(from directory: URL) async throws -> any MLXLMCommon.Tokenizer {
    let upstream = try await Tokenizers.AutoTokenizer.from(modelFolder: directory)
    return LocalTokenizerBridge(upstream)
  }
}

private struct LocalTokenizerBridge: MLXLMCommon.Tokenizer, @unchecked Sendable {
  private let upstream: any Tokenizers.Tokenizer

  init(_ upstream: any Tokenizers.Tokenizer) {
    self.upstream = upstream
  }

  func encode(text: String, addSpecialTokens: Bool) -> [Int] {
    upstream.encode(text: text, addSpecialTokens: addSpecialTokens)
  }

  func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
    upstream.decode(tokens: tokenIds, skipSpecialTokens: skipSpecialTokens)
  }

  func convertTokenToId(_ token: String) -> Int? {
    upstream.convertTokenToId(token)
  }

  func convertIdToToken(_ id: Int) -> String? {
    upstream.convertIdToToken(id)
  }

  var bosToken: String? { upstream.bosToken }
  var eosToken: String? { upstream.eosToken }
  var unknownToken: String? { upstream.unknownToken }

  func applyChatTemplate(
    messages: [[String: any Sendable]],
    tools: [[String: any Sendable]]?,
    additionalContext: [String: any Sendable]?
  ) throws -> [Int] {
    do {
      return try upstream.applyChatTemplate(
        messages: messages,
        tools: tools,
        additionalContext: additionalContext
      )
    } catch Tokenizers.TokenizerError.missingChatTemplate {
      throw MLXLMCommon.TokenizerError.missingChatTemplate
    }
  }
}
#endif
