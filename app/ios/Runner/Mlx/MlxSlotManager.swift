import Foundation
import UIKit
#if canImport(MLX)
import MLX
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

/// Exclusive 8 GB unified-memory slot state machine with crash-loop circuit breaker (`loading_guard`)
/// and 30-second background eviction to avoid iOS Jetsam and Metal background submission crashes.
final class MlxSlotManager {
  static let shared = MlxSlotManager()
  static let loadingGuardKey = "familypocket.mlx.loading_guard"
  static let backgroundEvictionDelay: TimeInterval = 25.0

  private let queue = DispatchQueue(label: "app.familypocket.mlx.slot")
  private let defaults: UserDefaults

  private(set) var activeSlot: BrainSlot = .none
  private(set) var activeModelPath: String?
  private(set) var asrLoaded: Bool = false
  private(set) var ttsLoaded: Bool = false
  private(set) var safeModeTripped: String?
  private(set) var cacheLimitBytes: Int = 512 * 1024 * 1024
  private var gpuExecutionAllowed: Bool = true

  private var backgroundTimer: DispatchWorkItem?
  private var backgroundTaskId: UIBackgroundTaskIdentifier = .invalid
  private var inFlightGeneration: Task<Void, Never>?
  var onSlotEvicted: ((String) -> Void)?

  var isGpuExecutionAllowed: Bool {
    queue.sync { gpuExecutionAllowed }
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

  /// Switches the exclusive brain slot, always evicting the previous slot and clearing GPU cache first.
  func switchBrainSlot(to target: BrainSlot, modelPath: String?) -> (ok: Bool, loadMs: Int) {
    let start = ProcessInfo.processInfo.systemUptime
    return queue.sync {
      if target != .none, let tripped = safeModeTripped, tripped == target.rawValue {
        return (false, 0)
      }
      if activeSlot == target && activeModelPath == modelPath {
        return (true, 0)
      }

      // Evict previous slot before allocating next weights to guarantee zero overlap in 8 GB RAM.
      inFlightGeneration?.cancel()
      inFlightGeneration = nil
      activeSlot = .none
      activeModelPath = nil
      clearGpuCacheLocked()

      if target == .none {
        let elapsed = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
        return (true, elapsed)
      }

      // Set loading_guard before weight mmap/load; cleared only after load succeeds.
      defaults.set(target.rawValue, forKey: Self.loadingGuardKey)
      defaults.synchronize()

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

      activeSlot = target
      activeModelPath = modelPath

      defaults.removeObject(forKey: Self.loadingGuardKey)
      defaults.synchronize()

      let elapsed = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
      return (true, elapsed)
    }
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

  func evictAll(reason: String, allowGpuCalls: Bool = true) {
    var didEvict = false
    queue.sync {
      inFlightGeneration?.cancel()
      inFlightGeneration = nil
      if activeSlot != .none || asrLoaded || ttsLoaded {
        didEvict = true
      }
      activeSlot = .none
      activeModelPath = nil
      asrLoaded = false
      ttsLoaded = false
      if allowGpuCalls {
        clearGpuCacheLocked()
      }
    }
    if didEvict {
      onSlotEvicted?(reason)
    }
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

  @objc private func handleDidEnterBackground() {
    let oldId = queue.sync { () -> UIBackgroundTaskIdentifier in
      backgroundTimer?.cancel()
      backgroundTimer = nil
      let id = backgroundTaskId
      backgroundTaskId = .invalid
      return id
    }
    if oldId != .invalid {
      UIApplication.shared.endBackgroundTask(oldId)
    }
    let newId = UIApplication.shared.beginBackgroundTask(withName: "familypocket.mlx.evict") { [weak self] in
      // Expiration handler may run off-main: CPU-only eviction (never submit Metal kernels in background).
      self?.evictAll(reason: "background_expired", allowGpuCalls: false)
      self?.endBackgroundTaskIfNeeded()
    }
    let item = DispatchWorkItem { [weak self] in
      self?.evictAll(reason: "background_timeout", allowGpuCalls: false)
      self?.endBackgroundTaskIfNeeded()
    }
    queue.sync {
      backgroundTaskId = newId
      backgroundTimer = item
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.backgroundEvictionDelay, execute: item)
  }

  @objc private func handleWillEnterForeground() {
    let oldId = queue.sync { () -> UIBackgroundTaskIdentifier in
      backgroundTimer?.cancel()
      backgroundTimer = nil
      gpuExecutionAllowed = true
      let id = backgroundTaskId
      backgroundTaskId = .invalid
      return id
    }
    if oldId != .invalid {
      UIApplication.shared.endBackgroundTask(oldId)
    }
  }

  @objc private func handleMemoryWarning() {
    let inFg = UIApplication.shared.applicationState == .active
    evictAll(reason: "memory_warning", allowGpuCalls: inFg)
  }

  private func endBackgroundTaskIfNeeded() {
    let id = queue.sync { () -> UIBackgroundTaskIdentifier in
      let current = backgroundTaskId
      backgroundTaskId = .invalid
      return current
    }
    if id != .invalid {
      UIApplication.shared.endBackgroundTask(id)
    }
  }
}
