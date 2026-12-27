import BackgroundTasks
import Flutter
import Foundation

/// Registers `dsh/mlx` (MethodChannel) and `dsh/mlx/events` (EventChannel) per spec section 5.1.
final class MlxChannel: NSObject, FlutterStreamHandler {
  private let methods: FlutterMethodChannel
  private let events: FlutterEventChannel
  private let workQueue = DispatchQueue(label: "app.familypocket.mlx.work", qos: .userInitiated)
  private var sink: FlutterEventSink?
  private static var nightlySyncRegistered = false

  init(messenger: any FlutterBinaryMessenger) {
    methods = FlutterMethodChannel(name: "dsh/mlx", binaryMessenger: messenger)
    events = FlutterEventChannel(name: "dsh/mlx/events", binaryMessenger: messenger)
    super.init()
    events.setStreamHandler(self)
    registerNightlySyncTask()

    MlxSlotManager.shared.onSlotEvicted = { [weak self] reason in
      self?.emit(["type": "slot_evicted", "reason": reason])
    }
    MlxSlotManager.shared.onInferenceSample = { [weak self] metrics in
      self?.emit(["type": "inference_sample", "metrics": metrics])
    }
    MlxTtsEngine.shared.onProgress = { [weak self] utteranceId, state in
      self?.emit(["type": "tts_progress", "utteranceId": utteranceId, "state": state])
    }
    MlxFluxEngine.shared.onStepProgress = { [weak self] step, total in
      self?.emit(["type": "flux_step", "step": step, "totalSteps": total])
    }

    methods.setMethodCallHandler { [weak self] call, result in
      self?.handle(call, result: result)
    }
  }

  private func registerNightlySyncTask() {
    guard !Self.nightlySyncRegistered, let bundleId = Bundle.main.bundleIdentifier else { return }
    Self.nightlySyncRegistered = true
    let taskId = "\(bundleId).nightly-sync"
    BGTaskScheduler.shared.register(forTaskWithIdentifier: taskId, using: nil) { [weak self] task in
      self?.scheduleNextNightlySync(taskId: taskId)
      let completion = TaskCompletionOnce()
      task.expirationHandler = {
        completion.finish(task, success: false)
      }
      self?.emit(["type": "nightly_sync_due"])
      // Give Dart sync loop a bounded window before completing the background processing task.
      DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 20.0) {
        completion.finish(task, success: true)
      }
    }
    scheduleNextNightlySync(taskId: taskId)
  }

  private func scheduleNextNightlySync(taskId: String) {
    let req = BGProcessingTaskRequest(identifier: taskId)
    req.requiresExternalPower = true
    req.requiresNetworkConnectivity = true
    req.earliestBeginDate = Date(timeIntervalSinceNow: 4 * 3600)
    try? BGTaskScheduler.shared.submit(req)
  }

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    sink = events
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    sink = nil
    return nil
  }

  private func emit(_ payload: [String: Any]) {
    onMain { [weak self] in self?.sink?(payload) }
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = arguments(call)
    switch call.method {
    case "getStatus":
      workQueue.async {
        let lb = MlxLoopbackServer.shared.startIfNeeded()
        let thermal = Self.thermalString(ProcessInfo.processInfo.thermalState)
        var payload: [String: Any] = [
          "loopbackPort": lb.port,
          "loopbackToken": lb.token,
          "activeBrainSlot": MlxSlotManager.shared.activeSlot.rawValue,
          "asrLoaded": MlxSlotManager.shared.asrLoaded,
          "ttsLoaded": MlxSlotManager.shared.ttsLoaded,
          "memoryFootprintMb": MlxSlotManager.shared.currentFootprintMb(),
          "thermalLevel": thermal,
          "inferenceWired": MlxLoopbackServer.inferenceWired,
          "ttsWired": MlxTtsEngine.ttsWired,
        ]
        if let tripped = MlxSlotManager.shared.safeModeTripped {
          payload["safeModeTripped"] = tripped
        }
        onMain { result(payload) }
      }

    case "switchBrainSlot":
      let slotName = (args["slot"] as? String) ?? "none"
      let slot = BrainSlot(rawValue: slotName) ?? .none
      let modelPath = args["modelPath"] as? String
      let retry = (args["retry"] as? Bool) ?? false
      workQueue.async {
        let res = MlxSlotManager.shared.switchBrainSlot(to: slot, modelPath: modelPath, retry: retry)
        onMain { result(["ok": res.ok, "loadMs": res.loadMs, "code": res.code]) }
      }

    case "startQuickVoiceCapture":
      let hotwords = (args["hotwords"] as? [String]) ?? []
      let contextPrompt = (args["contextPrompt"] as? String) ?? ""
      let silentFeedback = (args["silentFeedback"] as? Bool) ?? false
      let captureId = MlxAsrEngine.shared.startQuickCapture(
        hotwords: hotwords,
        contextPrompt: contextPrompt,
        silentFeedback: silentFeedback
      )
      result(["captureId": captureId])

    case "stopQuickVoiceCapture":
      let captureId = (args["captureId"] as? String) ?? ""
      // Capture and its IOSAudioSessionCoordinator lease are main-thread confined.
      let res = MlxAsrEngine.shared.stopQuickCapture(captureId: captureId)
      result([
        "transcript": res.transcript,
        "pinyinCandidates": res.pinyinCandidates,
        "durationMs": res.durationMs,
      ])

    case "speakTtsChunk":
      let utteranceId = (args["utteranceId"] as? String) ?? UUID().uuidString
      let text = (args["text"] as? String) ?? ""
      let voicepackPath = args["voicepackPath"] as? String
      let emotion = (args["emotion"] as? String) ?? "neutral"
      let styleInstruction = args["styleInstruction"] as? String
      let preferSystemFallback = (args["preferSystemFallback"] as? Bool) ?? false
      let ok = MlxTtsEngine.shared.speakChunk(
        utteranceId: utteranceId,
        text: text,
        voicepackPath: voicepackPath,
        emotion: emotion,
        styleInstruction: styleInstruction,
        preferSystemFallback: preferSystemFallback
      )
      result(["ok": ok])

    case "stopTts":
      MlxTtsEngine.shared.stop()
      result(["ok": true])

    case "encodeCustomVoicepack":
      let rawPcmPath = (args["rawPcmPath"] as? String) ?? ""
      let emotionTag = (args["emotionTag"] as? String) ?? "neutral"
      let outputVoicepackPath = (args["outputVoicepackPath"] as? String) ?? ""
      workQueue.async {
        let ok = MlxTtsEngine.shared.encodeCustomVoicepack(
          rawPcmPath: rawPcmPath,
          emotionTag: emotionTag,
          outputVoicepackPath: outputVoicepackPath
        )
        onMain { result(["ok": ok]) }
      }

    case "generateImage":
      let prompt = (args["prompt"] as? String) ?? ""
      let refImagePaths = (args["refImagePaths"] as? [String]) ?? []
      let width = (args["width"] as? Int) ?? 512
      let height = (args["height"] as? Int) ?? 512
      let steps = (args["steps"] as? Int) ?? 4
      workQueue.async {
        if let out = MlxFluxEngine.shared.generateImage(
          prompt: prompt,
          refImagePaths: refImagePaths,
          width: width,
          height: height,
          steps: steps
        ) {
          onMain { result(["imagePath": out.imagePath, "sha256": out.sha256, "elapsedMs": out.elapsedMs]) }
        } else {
          onMain { result(FlutterError(code: "FLUX_INTERRUPTED", message: "Image generation paused or interrupted", details: nil)) }
        }
      }

    case "embedAndDetectFaces":
      let texts = args["texts"] as? [String]
      let imagePath = args["imagePath"] as? String
      workQueue.async {
        var resp: [String: Any] = [:]
        if let texts {
          resp["embeddings"] = CoreMlEmbedFace.shared.embedTexts(texts)
        }
        if let imagePath {
          resp["detectedPersons"] = CoreMlEmbedFace.shared.detectFaces(imagePath: imagePath)
        }
        onMain { result(resp) }
      }

    case "runNativeTool":
      let tool = (args["tool"] as? String) ?? ""
      let title = (args["title"] as? String) ?? ""
      switch tool {
      case "ios_alarm":
        let fireAtMs = (args["fireAtMs"] as? Int64) ?? Int64((args["fireAtMs"] as? Int) ?? 0)
        IosNativeTools.shared.scheduleAlarm(title: title, fireAtMs: fireAtMs) { ok, detail in
          onMain { result(["ok": ok, "detail": detail]) }
        }
      case "ios_schedule":
        let startAtMs = (args["startAtMs"] as? Int64) ?? Int64((args["startAtMs"] as? Int) ?? 0)
        let endAtMs = (args["endAtMs"] as? Int64) ?? Int64((args["endAtMs"] as? Int) ?? 0)
        if endAtMs > startAtMs {
          IosNativeTools.shared.createCalendarEvent(title: title, startAtMs: startAtMs, endAtMs: endAtMs) { ok, detail in
            onMain { result(["ok": ok, "detail": detail]) }
          }
        } else {
          IosNativeTools.shared.createReminder(title: title, dueAtMs: startAtMs > 0 ? startAtMs : nil) { ok, detail in
            onMain { result(["ok": ok, "detail": detail]) }
          }
        }
      case "ios_shortcut":
        let ok = IosNativeTools.shared.runShortcut(name: title, input: args["input"] as? String)
        result(["ok": ok])
      default:
        result(["ok": false, "detail": "unknown_tool"])
      }

    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private static func thermalString(_ state: ProcessInfo.ThermalState) -> String {
    switch state {
    case .nominal: return "nominal"
    case .fair: return "fair"
    case .serious: return "serious"
    case .critical: return "critical"
    @unknown default: return "unknown"
    }
  }
}

/// Ensures a BGTask is completed exactly once even when expiration and the
/// bounded Dart sync window race.
private final class TaskCompletionOnce {
  private let lock = NSLock()
  private var completed = false

  func finish(_ task: BGTask, success: Bool) {
    lock.lock()
    let shouldComplete = !completed
    completed = true
    lock.unlock()
    if shouldComplete {
      task.setTaskCompleted(success: success)
    }
  }
}
