import Foundation
import UIKit
#if canImport(GemmaRuntime)
import GemmaRuntime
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
    case .gemma4_e2b: return 2500
    case .qwen35_4b: return 2500
    case .flux2_klein: return 2900
    }
  }
}

enum MlxGenerationError: LocalizedError {
  case unsupportedBuild
  case modelNotLoaded
  case gpuSuspended
  case busy
  case memoryBudget
  case thermalCritical
  case contextTooLong
  case cancelled
  case interrupted
  case incomplete
  case toolRejected
  case loadFailed(String)
  case generationFailed(String)

  var controlledCode: String {
    switch self {
    case .busy: return "model_busy"
    case .memoryBudget: return "memory_budget"
    case .contextTooLong: return "context_too_long"
    case .cancelled: return "cancelled"
    case .interrupted, .gpuSuspended, .thermalCritical: return "interrupted"
    case .incomplete: return "incomplete"
    case .toolRejected: return "tool_rejected"
    case .unsupportedBuild, .modelNotLoaded, .loadFailed, .generationFailed: return "generation_failed"
    }
  }

  var errorDescription: String? {
    switch self {
    case .busy: return "本机模型正忙，请稍后重试。"
    case .memoryBudget: return "设备可用内存不足，已保护性中止生成。"
    case .contextTooLong: return "输入超出本机 32,000 上下文上限。"
    case .cancelled: return "已取消生成。"
    case .interrupted, .gpuSuspended, .thermalCritical: return "生成已被系统状态中断。"
    case .incomplete: return "生成未完整结束。"
    case .toolRejected: return "工具调用格式无效。"
    case .unsupportedBuild: return "GemmaRuntime inference is not linked in this build"
    case .modelNotLoaded: return "No on-device Gemma model is currently loaded"
    case .loadFailed(let msg): return msg
    case .generationFailed(let msg): return msg
    }
  }
}

struct MlxGenerationResult {
  let text: String
  let finishReason: String
  let toolCalls: [[String: Any]]
  let inputTokens: Int
  let cachedTokens: Int
  let prefilledTokens: Int
  let outputTokens: Int
  let window: Int
}

/// Exclusive 8 GB unified-memory slot & single-lease coordinator backed by `GemmaRuntime`
/// (LiteRT-LM Gemma 4 E2B, 32,000 window, max 2 KV sessions).
final class MlxSlotManager {
  static let shared = MlxSlotManager()
  static let loadingGuardKey = "familypocket.mlx.loading_guard"
  static let backgroundEvictionDelay: TimeInterval = 25.0

  // Memory watermarks (MiB) using os_proc_available_memory() (Issue #11 R5 §5).
  static let preLoadRequiredMiB: Int = 2500 + 384 // 2884 MiB
  static let startGenMinAvailableMiB: Int = 512
  static let runtimeMinAvailableMiB: Int = 448
  static let repeatedWarningMinMiB: Int = 512
  static let singleSessionThresholdMiB: Int = 1536

  static var inferenceSupported: Bool {
    #if canImport(GemmaRuntime)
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
  private var epoch: UInt64 = 0
  private var switching: Bool = false
  private var activeLeaseId: UUID?
  private var activeGenerationCancelled: Bool = false
  private var activeGenerationDrainGroup: DispatchGroup?
  private var lastMemoryWarningUptime: TimeInterval = 0

  #if canImport(GemmaRuntime)
  private var gemmaEngine: GemmaEngine?
  #endif

  /// Optional test-only loader seam. Always `nil` in production so nonexistent paths fail loudly.
  var testLoadHandler: ((BrainSlot, String) -> Bool)?
  /// Optional test-only available memory seam (MiB).
  var testAvailableMemoryMiB: (() -> Int)?

  private var backgroundTimer: DispatchWorkItem?
  private var backgroundTaskId: UIBackgroundTaskIdentifier = .invalid
  private var inFlightGeneration: Task<Void, Never>?
  var onSlotEvicted: ((String) -> Void)?
  var onInferenceSample: (([String: Int]) -> Void)?

  var isGpuExecutionAllowed: Bool {
    queue.sync { gpuExecutionAllowed }
  }

  var hasLoadedModel: Bool {
    queue.sync { hasLoadedModelLocked() }
  }

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    if let stuckSlot = defaults.string(forKey: Self.loadingGuardKey), !stuckSlot.isEmpty {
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

  func estimatedFootprintMb() -> Int {
    queue.sync {
      activeSlot.estimatedMb + (asrLoaded ? 675 : 0) + (ttsLoaded ? 480 : 0)
    }
  }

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

  func availableMemoryMiB() -> Int {
    if let seam = testAvailableMemoryMiB { return seam() }
    #if os(iOS) && !targetEnvironment(simulator)
    let bytes = os_proc_available_memory()
    if bytes > 0 {
      return Int(bytes / (1024 * 1024))
    }
    #endif
    return 4096
  }

  private func hasLoadedModelLocked() -> Bool {
    #if canImport(GemmaRuntime)
    return activeSlot == .gemma4_e2b && (gemmaEngine != nil || testLoadHandler != nil)
    #else
    return activeSlot == .gemma4_e2b && testLoadHandler != nil
    #endif
  }

  /// Atomically acquires the single execution lease for [expectedModel] BEFORE sending SSE headers.
  /// Returns nil (caller responds HTTP 503 `model_busy`) if another generation or switch is active.
  func acquireGenerationLease(expectedModel: String) -> Result<UUID, MlxGenerationError> {
    return queue.sync {
      guard Self.inferenceSupported || testLoadHandler != nil else {
        return .failure(.unsupportedBuild)
      }
      guard gpuExecutionAllowed else {
        return .failure(.gpuSuspended)
      }
      guard ProcessInfo.processInfo.thermalState != .critical else {
        return .failure(.thermalCritical)
      }
      guard !switching, activeLeaseId == nil else {
        return .failure(.busy)
      }
      guard activeSlot == .gemma4_e2b, hasLoadedModelLocked(), expectedModel == BrainSlot.gemma4_e2b.rawValue else {
        return .failure(.modelNotLoaded)
      }
      // Check available memory before starting generation (512 MiB).
      if availableMemoryMiB() < Self.startGenMinAvailableMiB {
        #if canImport(GemmaRuntime)
        gemmaEngine?.discardConversation()
        #endif
        if availableMemoryMiB() < Self.startGenMinAvailableMiB {
          return .failure(.memoryBudget)
        }
      }
      let lease = UUID()
      activeLeaseId = lease
      activeGenerationCancelled = false
      let group = DispatchGroup()
      group.enter()
      activeGenerationDrainGroup = group
      return .success(lease)
    }
  }

  func releaseGenerationLease(_ lease: UUID) {
    queue.sync {
      guard activeLeaseId == lease else { return }
      activeLeaseId = nil
      activeGenerationCancelled = false
      inFlightGeneration = nil
      let group = activeGenerationDrainGroup
      activeGenerationDrainGroup = nil
      group?.leave()
    }
  }

  func registerInFlightTask(_ task: Task<Void, Never>) {
    queue.sync {
      inFlightGeneration = task
    }
  }

  func cancelInFlight() {
    queue.sync {
      activeGenerationCancelled = true
      inFlightGeneration?.cancel()
    }
  }

  /// Switches the exclusive brain slot (only `.gemma4_e2b` and `.none` are accepted for chat).
  /// Cancels any active generation and waits up to 2 s to drain; returns `busy` if drain times out.
  func switchBrainSlot(to target: BrainSlot, modelPath: String?, retry: Bool = false) -> (ok: Bool, loadMs: Int, code: String) {
    let start = ProcessInfo.processInfo.systemUptime

    // Only `.none` and `.gemma4_e2b` are supported on phone (Issue #11 R5 §0.1 & §5).
    if target != .none && target != .gemma4_e2b {
      return (false, 0, "unsupported_slot")
    }

    // Wait up to 2s to drain an active generation before switching.
    let drainGroup: DispatchGroup? = queue.sync {
      if target == activeSlot && activeModelPath == modelPath && (target == .none || hasLoadedModelLocked()) {
        return nil
      }
      if activeLeaseId != nil {
        activeGenerationCancelled = true
        inFlightGeneration?.cancel()
        return activeGenerationDrainGroup
      }
      return nil
    }
    if let drainGroup {
      let drained = drainGroup.wait(timeout: .now() + 2.0) == .success
      if !drained {
        let elapsed = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
        return (false, elapsed, "busy")
      }
    }

    // Check fast-path reuse and claim `switching` atomically.
    let prep: (alreadyReady: Bool, blockedCode: String?, loadEpoch: UInt64, cleanPath: String) = queue.sync {
      if retry && safeModeTripped == target.rawValue {
        safeModeTripped = nil
      }
      if target != .none, let tripped = safeModeTripped, tripped == target.rawValue {
        return (false, "safe_mode_tripped", epoch, "")
      }
      if activeSlot == target && activeModelPath == modelPath && (target == .none || hasLoadedModelLocked()) {
        return (true, nil, epoch, modelPath ?? "")
      }
      if switching || activeLeaseId != nil {
        return (false, "busy", epoch, "")
      }
      switching = true
      epoch &+= 1
      let myEpoch = epoch

      evictCurrentLocked()

      if target == .none {
        switching = false
        return (true, nil, myEpoch, "")
      }
      if !gpuExecutionAllowed {
        switching = false
        return (false, "background_suspended", myEpoch, "")
      }
      if ProcessInfo.processInfo.thermalState == .critical {
        switching = false
        return (false, "thermal_critical", myEpoch, "")
      }
      let trimmed = modelPath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      if trimmed.isEmpty {
        switching = false
        return (false, "invalid_path", myEpoch, "")
      }
      return (false, nil, myEpoch, trimmed)
    }

    if prep.alreadyReady {
      let elapsed = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
      return (true, elapsed, "ok")
    }
    if let code = prep.blockedCode {
      let elapsed = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
      return (false, elapsed, code)
    }

    // Test seam for unit tests without gigabyte weights on disk.
    if let testLoader = testLoadHandler {
      let loaded = testLoader(target, prep.cleanPath)
      queue.sync {
        defer { switching = false }
        if loaded && epoch == prep.loadEpoch && gpuExecutionAllowed {
          activeSlot = target
          activeModelPath = prep.cleanPath
        }
      }
      let elapsed = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
      return (loaded, elapsed, loaded ? "ok" : "load_failed")
    }

    // Verify directory exists before checking memory & loading.
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: prep.cleanPath, isDirectory: &isDir), isDir.boolValue else {
      queue.sync { switching = false }
      let elapsed = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
      return (false, elapsed, "model_not_found")
    }

    // Check pre-load memory watermark with bounded retry delays (0, 100, 250, 500, 900 ms; + 1250, 1500 ms manual).
    let delaysMs = retry ? [0, 100, 250, 500, 900, 1250, 1500] : [0, 100, 250, 500, 900]
    var memOk = false
    for ms in delaysMs {
      if ms > 0 { Thread.sleep(forTimeInterval: Double(ms) / 1000.0) }
      if availableMemoryMiB() >= Self.preLoadRequiredMiB {
        memOk = true
        break
      }
    }
    if !memOk {
      queue.sync { switching = false }
      let elapsed = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
      return (false, elapsed, "memory_budget")
    }

    // Persist loading_guard before allocating GemmaEngine; cleared after load completes or throws.
    defaults.set(target.rawValue, forKey: Self.loadingGuardKey)
    defaults.synchronize()

    #if canImport(GemmaRuntime)
    var loadedEngine: GemmaEngine?
    var loadErrorCode = "load_failed"
    do {
      let modelDir = URL(fileURLWithPath: prep.cleanPath, isDirectory: true)
      let maxSess = (availableMemoryMiB() < Self.singleSessionThresholdMiB || ProcessInfo.processInfo.thermalState == .serious) ? 1 : 2
      loadedEngine = try GemmaEngine(directory: modelDir, window: GemmaEngine.maxProductionWindow, maxSessions: maxSess)
    } catch {
      loadedEngine = nil
      loadErrorCode = "load_failed"
    }
    defaults.removeObject(forKey: Self.loadingGuardKey)
    defaults.synchronize()

    let finalOk: Bool = queue.sync {
      defer { switching = false }
      guard let engine = loadedEngine else { return false }
      guard epoch == prep.loadEpoch,
            gpuExecutionAllowed,
            ProcessInfo.processInfo.thermalState != .critical,
            availableMemoryMiB() >= Self.runtimeMinAvailableMiB else {
        engine.close()
        return false
      }
      gemmaEngine = engine
      activeSlot = target
      activeModelPath = prep.cleanPath
      return true
    }
    let elapsed = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
    return (finalOk, elapsed, finalOk ? "ok" : loadErrorCode)
    #else
    defaults.removeObject(forKey: Self.loadingGuardKey)
    defaults.synchronize()
    queue.sync { switching = false }
    let elapsed = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
    return (false, elapsed, "unsupported_build")
    #endif
  }

  /// Runs streaming generation under an already-acquired [lease].
  func generateChat(
    lease: UUID,
    messages: [GemmaMessage],
    tools: [GemmaTool],
    maxTokens: Int,
    temperature: Double,
    sessionID: String?,
    onChunk: @escaping @Sendable (String) -> Void
  ) async throws -> MlxGenerationResult {
    #if canImport(GemmaRuntime)
    let prepStart = ProcessInfo.processInfo.systemUptime
    let engine: GemmaEngine? = queue.sync {
      guard activeLeaseId == lease, gpuExecutionAllowed else { return nil }
      if availableMemoryMiB() < Self.singleSessionThresholdMiB || ProcessInfo.processInfo.thermalState == .serious {
        gemmaEngine?.setMaxSessions(1)
      } else {
        gemmaEngine?.setMaxSessions(2)
      }
      return gemmaEngine
    }
    guard let engine else {
      throw MlxGenerationError.modelNotLoaded
    }

    var firstTextMs = -1
    var firstToolMs = -1
    let genStart = ProcessInfo.processInfo.systemUptime
    let prepareMs = Int((genStart - prepStart) * 1000)

    do {
      let reply = try engine.generate(
        messages: messages,
        tools: tools,
        maxTokens: maxTokens,
        temperature: temperature,
        sessionID: sessionID,
        shouldContinue: { [weak self] in
          guard let self else { return false }
          let ok = self.queue.sync {
            self.activeLeaseId == lease && !self.activeGenerationCancelled && self.gpuExecutionAllowed
          }
          guard ok else { return false }
          guard ProcessInfo.processInfo.thermalState != .critical else { return false }
          return self.availableMemoryMiB() >= Self.runtimeMinAvailableMiB
        },
        onChunk: { chunk in
          if firstTextMs < 0 && !chunk.isEmpty {
            firstTextMs = Int((ProcessInfo.processInfo.systemUptime - genStart) * 1000)
          }
          onChunk(chunk)
        }
      )

      let totalMs = Int((ProcessInfo.processInfo.systemUptime - genStart) * 1000)
      if !reply.toolCalls.isEmpty && firstToolMs < 0 {
        firstToolMs = totalMs
      }

      // Emit fixed integer-whitelist telemetry sample (Issue #11 R5 §5).
      let sample: [String: Int] = [
        "model": 3,
        "rendered": reply.inputTokens,
        "prefilled": reply.prefilledTokens,
        "cached": reply.cachedTokens,
        "generated": reply.outputTokens,
        "prepareMs": prepareMs,
        "firstTextMs": firstTextMs,
        "firstToolMs": firstToolMs,
        "promptUs": Int(clamping: reply.promptUs),
        "decodeUs": Int(clamping: reply.decodeUs),
        "totalMs": totalMs,
        "stop": reply.finishReason.telemetryStopCode,
        "usedMiB": currentFootprintMb(),
        "availableMiB": availableMemoryMiB(),
        "rejectedTools": reply.rejectedTools,
        "recoveredTools": reply.recoveredTools,
      ]
      onInferenceSample?(sample)

      let mappedTools: [[String: Any]] = reply.toolCalls.map { tc in
        [
          "id": tc.id,
          "name": tc.name,
          "arguments": tc.argumentsObject() ?? [:],
        ]
      }
      return MlxGenerationResult(
        text: reply.text,
        finishReason: reply.finishReason.rawValue,
        toolCalls: mappedTools,
        inputTokens: reply.inputTokens,
        cachedTokens: reply.cachedTokens,
        prefilledTokens: reply.prefilledTokens,
        outputTokens: reply.outputTokens,
        window: reply.window
      )
    } catch let err as GemmaError {
      switch err {
      case .contextTooLong: throw MlxGenerationError.contextTooLong
      case .cancelled: throw MlxGenerationError.cancelled
      case .interrupted: throw MlxGenerationError.interrupted
      case .emptyOutput, .incompleteOutput, .incompleteToolCall, .repetitionLoop: throw MlxGenerationError.incomplete
      case .toolRejected, .invalidTools: throw MlxGenerationError.toolRejected
      default: throw MlxGenerationError.generationFailed(err.localizedDescription)
      }
    }
    #else
    throw MlxGenerationError.unsupportedBuild
    #endif
  }

  func discardAllConversations() {
    queue.sync {
      #if canImport(GemmaRuntime)
      gemmaEngine?.discardConversation()
      #endif
    }
  }

  func setAsrLoaded(_ loaded: Bool) { queue.sync { asrLoaded = loaded } }
  func setTtsLoaded(_ loaded: Bool) { queue.sync { ttsLoaded = loaded } }
  func setCacheLimit(_ bytes: Int) { queue.sync { cacheLimitBytes = bytes } }

  /// Evicts all loaded weights (called on thermal critical or background timeout).
  func evictAll(reason: String) {
    var shouldNotify = false
    queue.sync {
      epoch &+= 1
      activeGenerationCancelled = true
      inFlightGeneration?.cancel()
      let hadLoaded = activeSlot != .none || hasLoadedModelLocked()
      evictCurrentLocked()
      asrLoaded = false
      ttsLoaded = false
      shouldNotify = hadLoaded
    }
    if shouldNotify {
      onSlotEvicted?(reason)
    }
  }

  private func evictCurrentLocked() {
    #if canImport(GemmaRuntime)
    gemmaEngine?.close()
    gemmaEngine = nil
    #endif
    activeSlot = .none
    activeModelPath = nil
  }

  @objc func handleWillResignActive() {
    queue.sync {
      gpuExecutionAllowed = false
      activeGenerationCancelled = true
      inFlightGeneration?.cancel()
      #if canImport(GemmaRuntime)
      gemmaEngine?.discardConversation()
      #endif
    }
  }

  @objc func handleDidBecomeActive() {
    queue.sync {
      gpuExecutionAllowed = true
      backgroundTimer?.cancel()
      backgroundTimer = nil
      endBackgroundTaskLocked()
    }
  }

  @objc func handleDidEnterBackground() {
    queue.sync {
      gpuExecutionAllowed = false
      activeGenerationCancelled = true
      inFlightGeneration?.cancel()
      #if canImport(GemmaRuntime)
      gemmaEngine?.discardConversation()
      #endif
      backgroundTimer?.cancel()
      endBackgroundTaskLocked()

      backgroundTaskId = UIApplication.shared.beginBackgroundTask(withName: "FamilyPocket.GemmaEvict") { [weak self] in
        self?.evictAll(reason: "background_task_expired")
        self?.queue.sync { self?.endBackgroundTaskLocked() }
      }

      let work = DispatchWorkItem { [weak self] in
        self?.evictAll(reason: "background_timeout_25s")
        self?.queue.sync { self?.endBackgroundTaskLocked() }
      }
      backgroundTimer = work
      queue.asyncAfter(deadline: .now() + Self.backgroundEvictionDelay, execute: work)
    }
  }

  @objc func handleWillEnterForeground() {
    queue.sync {
      gpuExecutionAllowed = true
      backgroundTimer?.cancel()
      backgroundTimer = nil
      endBackgroundTaskLocked()
    }
  }

  @objc func handleMemoryWarning() {
    let now = ProcessInfo.processInfo.systemUptime
    let shouldEvict: Bool = queue.sync {
      #if canImport(GemmaRuntime)
      gemmaEngine?.discardConversation()
      #endif
      let repeated = (now - lastMemoryWarningUptime) < 30.0
      lastMemoryWarningUptime = now
      let minKeep = repeated ? Self.repeatedWarningMinMiB : Self.runtimeMinAvailableMiB
      let avail = availableMemoryMiB()
      if !gpuExecutionAllowed || avail < minKeep {
        return true
      }
      return false
    }
    if shouldEvict {
      evictAll(reason: "memory_warning")
    }
  }

  private func endBackgroundTaskLocked() {
    if backgroundTaskId != .invalid {
      let id = backgroundTaskId
      backgroundTaskId = .invalid
      UIApplication.shared.endBackgroundTask(id)
    }
  }
}
