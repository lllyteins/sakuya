import CLiteRTLM
import CryptoKit
import Foundation

/// Owns the native `LiteRtLmEngine` handle, serializes all inference calls,
/// and implements the Section 5 dual-session KV cache with oldest-first eviction.
internal final class SmallBatchEngine: @unchecked Sendable {
    private struct CachedSession {
        let owner: String
        let signature: String
        let handle: OpaquePointer
        let tokenCount: Int
    }

    private final class StreamContext {
        let lock = NSLock()
        let doneSemaphore = DispatchSemaphore(value: 0)
        let declaredToolNames: Set<String>
        let onChunk: (@Sendable (String) -> Void)?
        let conversationHandle: OpaquePointer

        var chunks: [String] = []
        var fullText: String = ""
        var toolCalls: [GemmaToolCall] = []
        var rejectedTools: Int = 0
        var recoveredTools: Int = 0
        var incompleteToolCallReason: String?
        var repetitionLoopDetected: Bool = false
        var didReceiveTerminal: Bool = false
        var rawFinishReason: String?
        var streamErrorMessage: String?
        var streamStatusCode: LiteRtLmStatusCode = kLiteRtLmStatusOk
        var cancelRequested: Bool = false
        private var finished: Bool = false

        init(
            conversationHandle: OpaquePointer,
            declaredToolNames: Set<String>,
            onChunk: (@Sendable (String) -> Void)?
        ) {
            self.conversationHandle = conversationHandle
            self.declaredToolNames = declaredToolNames
            self.onChunk = onChunk
        }

        func markFinishedOnce() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if finished { return false }
            finished = true
            return true
        }
    }

    private let executionQueue = DispatchQueue(label: "app.familypocket.gemma.engine.serial")
    private let stateLock = NSLock()

    private var engineHandle: OpaquePointer?
    private var sessions: [CachedSession] = []
    private var maxSessions: Int
    private var activeSessionOwner: String?
    private var activeInvalidated: Bool = false
    private let configuredWindow: Int
    private let backend: GemmaBackend

    init(
        modelURL: URL,
        window: Int,
        backend: GemmaBackend,
        residency: Bool?,
        maxSessions: Int
    ) throws {
        self.configuredWindow = window
        self.backend = backend
        self.maxSessions = max(0, min(2, maxSessions))

        // Silence noisy info logs unless explicitly overridden.
        _ = litert_lm_set_min_log_level(kLiteRtLmLogSeverityWarning)

        var settings: OpaquePointer?
        let backendStr = backend == .cpu ? "cpu" : "gpu"
        let createSettingsStatus = litert_lm_engine_settings_create(
            modelURL.path,
            backendStr,
            "cpu",
            "cpu",
            &settings
        )
        guard createSettingsStatus == kLiteRtLmStatusOk, let settings else {
            throw GemmaError.engineFailed(Self.lastError("litert_lm_engine_settings_create", createSettingsStatus))
        }
        defer { litert_lm_engine_settings_delete(settings) }

        try Self.check(
            litert_lm_engine_settings_set_max_num_tokens(settings, Int32(window)),
            "litert_lm_engine_settings_set_max_num_tokens"
        )
        try Self.check(
            litert_lm_engine_settings_set_num_threads(settings, Int32(GemmaEngine.cpuThreadCount)),
            "litert_lm_engine_settings_set_num_threads"
        )
        try Self.check(
            litert_lm_engine_settings_set_prefill_chunk_size(settings, Int32(GemmaEngine.prefillChunkSize)),
            "litert_lm_engine_settings_set_prefill_chunk_size"
        )
        try Self.check(
            litert_lm_engine_settings_enable_benchmark(settings),
            "litert_lm_engine_settings_enable_benchmark"
        )

        let cacheDir = Self.makeCacheDir(modelURL: modelURL, backend: backend, window: window)
        try Self.check(
            litert_lm_engine_settings_set_cache_dir(settings, cacheDir),
            "litert_lm_engine_settings_set_cache_dir"
        )

        // Critical memory invariant (Section 4.3):
        // Select ONLY prefill_128 and decode so prefill_1024 is never compiled.
        let sigNames = ["prefill_128", "decode"]
        let cStrings = sigNames.map { strdup($0) }
        defer { cStrings.forEach { free($0) } }
        let sigStatus: LiteRtLmStatusCode = cStrings.withUnsafeBufferPointer { buf in
            let constPtrs = buf.map { UnsafePointer<CChar>($0) }
            return constPtrs.withUnsafeBufferPointer { ptrBuf in
                litert_lm_engine_settings_set_selected_signatures(
                    settings,
                    ptrBuf.baseAddress,
                    ptrBuf.count
                )
            }
        }
        try Self.check(sigStatus, "litert_lm_engine_settings_set_selected_signatures")

        if let residency {
            try Self.check(
                litert_lm_engine_settings_set_gpu_enable_metal_residency_set(settings, residency),
                "litert_lm_engine_settings_set_gpu_enable_metal_residency_set"
            )
        }

        var engine: OpaquePointer?
        let engineStatus = litert_lm_engine_create(settings, &engine)
        guard engineStatus == kLiteRtLmStatusOk, let engine else {
            throw GemmaError.engineFailed(Self.lastError("litert_lm_engine_create", engineStatus))
        }
        self.engineHandle = engine
    }

    deinit {
        close()
    }

    func setMaxSessions(_ count: Int) {
        let clamped = max(0, min(2, count))
        var toDelete: [OpaquePointer] = []
        stateLock.lock()
        maxSessions = clamped
        while sessions.count > maxSessions {
            toDelete.append(sessions.removeFirst().handle)
        }
        stateLock.unlock()
        for handle in toDelete {
            litert_lm_conversation_delete(handle)
        }
    }

    func discardAllConversations() {
        var toDelete: [OpaquePointer] = []
        stateLock.lock()
        toDelete = sessions.map { $0.handle }
        sessions.removeAll()
        if activeSessionOwner != nil {
            activeInvalidated = true
        }
        stateLock.unlock()
        for handle in toDelete {
            litert_lm_conversation_delete(handle)
        }
    }

    func discardConversation(sessionID: String) {
        var toDelete: [OpaquePointer] = []
        stateLock.lock()
        sessions.removeAll { entry in
            if entry.owner == sessionID {
                toDelete.append(entry.handle)
                return true
            }
            return false
        }
        if activeSessionOwner == sessionID {
            activeInvalidated = true
        }
        stateLock.unlock()
        for handle in toDelete {
            litert_lm_conversation_delete(handle)
        }
    }

    func close() {
        executionQueue.sync {
            var toDelete: [OpaquePointer] = []
            let engine: OpaquePointer?
            stateLock.lock()
            toDelete = sessions.map { $0.handle }
            sessions.removeAll()
            activeSessionOwner = nil
            activeInvalidated = true
            engine = engineHandle
            engineHandle = nil
            stateLock.unlock()

            // Engine lifetime invariant: destroy all conversations before destroying the engine.
            for handle in toDelete {
                litert_lm_conversation_delete(handle)
            }
            if let engine {
                litert_lm_engine_delete(engine)
            }
        }
    }

    func generate(
        prepared: PreparedTurn,
        maxTokens: Int,
        temperature: Double,
        sessionID: String?,
        shouldContinue: (@Sendable () -> Bool)?,
        onChunk: (@Sendable (String) -> Void)?
    ) throws -> GemmaReply {
        return try executionQueue.sync {
            try generateLocked(
                prepared: prepared,
                maxTokens: maxTokens,
                temperature: temperature,
                sessionID: sessionID,
                shouldContinue: shouldContinue,
                onChunk: onChunk
            )
        }
    }

    // MARK: - Core Serialized Generation + Dual-Session KV Cache

    private func generateLocked(
        prepared: PreparedTurn,
        maxTokens: Int,
        temperature: Double,
        sessionID: String?,
        shouldContinue: (@Sendable () -> Bool)?,
        onChunk: (@Sendable (String) -> Void)?
    ) throws -> GemmaReply {
        let clampedTemp = min(max(temperature, 0.0), 2.0)

        let engine: OpaquePointer?
        let currentMaxSessions: Int
        stateLock.lock()
        engine = engineHandle
        currentMaxSessions = maxSessions
        stateLock.unlock()

        guard let engine else {
            throw GemmaError.engineFailed("engine is closed")
        }

        // Check cancellation before touching native handles.
        if Task.isCancelled || (shouldContinue?() == false) {
            throw GemmaError.cancelled
        }

        let normalizedSessionID = sessionID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let eligibleForKV =
            (normalizedSessionID != nil && !(normalizedSessionID!.isEmpty))
            && !prepared.hasMedia
            && prepared.lastRoleIsUser
            && currentMaxSessions > 0

        let prefixSignature: String?
        if eligibleForKV, let owner = normalizedSessionID {
            prefixSignature = try GemmaEngine.computeSessionSignature(
                owner: owner,
                temperature: clampedTemp,
                maxTokens: maxTokens,
                tools: prepared.toolsCanonical,
                prefix: prepared.prefixForSignature
            )
        } else {
            prefixSignature = nil
        }

        // Step 1: Take matching session from oldest-first queue and reserve slot BEFORE allocation.
        var reusedHandle: OpaquePointer?
        var oldTokenCount: Int = 0
        var evictedHandles: [OpaquePointer] = []

        stateLock.lock()
        activeSessionOwner = normalizedSessionID ?? "__ephemeral__"
        activeInvalidated = false

        if let owner = normalizedSessionID, let expectedSig = prefixSignature {
            if let idx = sessions.firstIndex(where: { $0.owner == owner }) {
                let entry = sessions.remove(at: idx)
                if entry.signature == expectedSig {
                    reusedHandle = entry.handle
                    oldTokenCount = entry.tokenCount
                } else {
                    evictedHandles.append(entry.handle)
                }
            }
        }

        // Reserve one slot for the active conversation before creating a new one
        // so we never hold 3 conversations simultaneously.
        let idleLimit = max(0, maxSessions - 1)
        while sessions.count > idleLimit {
            evictedHandles.append(sessions.removeFirst().handle)
        }
        stateLock.unlock()

        for h in evictedHandles {
            litert_lm_conversation_delete(h)
        }

        defer {
            stateLock.lock()
            activeSessionOwner = nil
            activeInvalidated = false
            stateLock.unlock()
        }

        // Step 2: Obtain or create conversation handle.
        let convHandle: OpaquePointer
        let isCacheHit: Bool
        if let reusedHandle {
            convHandle = reusedHandle
            isCacheHit = true
        } else {
            convHandle = try createConversation(
                engine: engine,
                prepared: prepared,
                maxTokens: maxTokens,
                temperature: clampedTemp
            )
            isCacheHit = false
        }

        var keepHandle = false
        defer {
            if !keepHandle {
                litert_lm_conversation_delete(convHandle)
            }
        }

        // Step 3: Stream last message with ~50 ms cancellation polling.
        let streamCtx = StreamContext(
            conversationHandle: convHandle,
            declaredToolNames: prepared.declaredToolNames,
            onChunk: onChunk
        )
        let unmanagedCtx = Unmanaged.passRetained(streamCtx)
        let userData = unmanagedCtx.toOpaque()

        let startStatus = litert_lm_conversation_send_message_stream(
            convHandle,
            prepared.lastMessageJSON,
            nil,
            nil,
            Self.streamCallback,
            userData
        )
        if startStatus != kLiteRtLmStatusOk {
            unmanagedCtx.release()
            let errMsg = Self.lastError("litert_lm_conversation_send_message_stream", startStatus)
            if Self.isContextExhausted(status: startStatus, message: errMsg) {
                throw GemmaError.contextTooLong(errMsg)
            }
            throw GemmaError.engineFailed(errMsg)
        }

        // Poll every ~50 ms until terminal callback arrives.
        var cancelledByCaller = false
        while true {
            let waitResult = streamCtx.doneSemaphore.wait(timeout: .now() + .milliseconds(50))
            if waitResult == .success {
                break
            }
            let shouldStop = Task.isCancelled || (shouldContinue?() == false)
            if shouldStop {
                streamCtx.lock.lock()
                let needCancel = !streamCtx.cancelRequested
                if needCancel {
                    streamCtx.cancelRequested = true
                }
                streamCtx.lock.unlock()
                if needCancel {
                    cancelledByCaller = true
                    _ = litert_lm_conversation_cancel_process(convHandle)
                }
            }
        }

        // Step 4: Inspect stream outcome.
        streamCtx.lock.lock()
        let text = streamCtx.fullText
        let toolCalls = streamCtx.toolCalls
        let rejectedTools = streamCtx.rejectedTools
        let recoveredTools = streamCtx.recoveredTools
        let incompleteToolCall = streamCtx.incompleteToolCallReason
        let repetitionLoop = streamCtx.repetitionLoopDetected
        let didReceiveTerminal = streamCtx.didReceiveTerminal
        let rawFinishReason = streamCtx.rawFinishReason
        let streamError = streamCtx.streamErrorMessage
        let streamStatus = streamCtx.streamStatusCode
        streamCtx.lock.unlock()

        if cancelledByCaller {
            throw GemmaError.cancelled
        }
        if repetitionLoop {
            throw GemmaError.repetitionLoop
        }
        if let streamError {
            if streamStatus == kLiteRtLmStatusCancelled {
                throw GemmaError.cancelled
            }
            if Self.isContextExhausted(status: streamStatus, message: streamError) {
                throw GemmaError.contextTooLong(streamError)
            }
            throw GemmaError.engineFailed(streamError)
        }
        guard didReceiveTerminal else {
            throw GemmaError.incompleteOutput("stream ended without terminal chunk")
        }
        if let incompleteToolCall {
            throw GemmaError.incompleteToolCall(incompleteToolCall)
        }

        // Step 5: Read benchmark info (LAST prefill and decode turn, NOT index 0) & token count.
        let stats = Self.readBenchmarkStats(conversation: convHandle, fallbackWindow: configuredWindow)
        let newTokenCount = Self.readTokenCount(conversation: convHandle)

        let cachedTokens = isCacheHit ? oldTokenCount : 0
        let prefilledTokens = stats.prefillTokens
        let outputTokens = stats.decodeTokens
        let inputTokens = cachedTokens + prefilledTokens
        let actualWindow = stats.window

        // Step 6: Classify finish reason.
        let finishReason: GemmaFinishReason
        if rawFinishReason == "max_tokens" {
            // Context window exhausted: do not publish truncated tool calls.
            if !toolCalls.isEmpty {
                throw GemmaError.incompleteToolCall("tool call truncated by context window")
            }
            finishReason = .context
        } else if outputTokens >= maxTokens && rawFinishReason == "stop" {
            // Reached maxTokens output cap: never publish truncated tool calls.
            if !toolCalls.isEmpty {
                throw GemmaError.incompleteToolCall("tool call truncated at maxTokens (\(maxTokens))")
            }
            finishReason = .length
        } else if !toolCalls.isEmpty {
            finishReason = .toolCalls
        } else {
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw GemmaError.emptyOutput
            }
            finishReason = .stop
        }

        // Step 7: Return handle to dual-session KV cache ONLY when all Section 5 invariants hold.
        stateLock.lock()
        let wasInvalidated = activeInvalidated
        let latestMaxSessions = maxSessions
        stateLock.unlock()

        let canCache =
            eligibleForKV
            && !wasInvalidated
            && latestMaxSessions > 0
            && finishReason == .stop
            && !text.isEmpty
            && toolCalls.isEmpty
            && newTokenCount > oldTokenCount
            && newTokenCount < actualWindow

        if canCache, let owner = normalizedSessionID {
            let assistantMsg: [String: Any] = [
                "role": "assistant",
                "content": [["type": "text", "text": text]],
            ]
            let nextPrefix = prepared.prefixForSignature + [prepared.lastMessageObject, assistantMsg]
            if let nextSig = try? GemmaEngine.computeSessionSignature(
                owner: owner,
                temperature: clampedTemp,
                maxTokens: maxTokens,
                tools: prepared.toolsCanonical,
                prefix: nextPrefix
            ) {
                var extraEvicted: [OpaquePointer] = []
                stateLock.lock()
                if !activeInvalidated && maxSessions > 0 {
                    // Remove any stale entry for same owner and enforce maxSessions.
                    sessions.removeAll { entry in
                        if entry.owner == owner {
                            extraEvicted.append(entry.handle)
                            return true
                        }
                        return false
                    }
                    while sessions.count >= maxSessions {
                        extraEvicted.append(sessions.removeFirst().handle)
                    }
                    sessions.append(
                        CachedSession(
                            owner: owner,
                            signature: nextSig,
                            handle: convHandle,
                            tokenCount: newTokenCount
                        )
                    )
                    keepHandle = true
                }
                stateLock.unlock()

                for h in extraEvicted {
                    litert_lm_conversation_delete(h)
                }
            }
        }

        return GemmaReply(
            text: text,
            finishReason: finishReason,
            toolCalls: toolCalls,
            inputTokens: inputTokens,
            cachedTokens: cachedTokens,
            prefilledTokens: prefilledTokens,
            outputTokens: outputTokens,
            window: actualWindow,
            promptUs: stats.promptUs,
            decodeUs: stats.decodeUs,
            rejectedTools: rejectedTools,
            recoveredTools: recoveredTools
        )
    }

    // MARK: - Conversation Creation

    private func createConversation(
        engine: OpaquePointer,
        prepared: PreparedTurn,
        maxTokens: Int,
        temperature: Double
    ) throws -> OpaquePointer {
        var sampler: OpaquePointer?
        try Self.check(
            litert_lm_sampler_params_create(kLiteRtLmSamplerTypeTopP, &sampler),
            "litert_lm_sampler_params_create"
        )
        guard let sampler else {
            throw GemmaError.engineFailed("sampler creation returned null")
        }
        defer { litert_lm_sampler_params_delete(sampler) }

        let topK: Int32 = temperature <= 0.0 ? 1 : 40
        try Self.check(litert_lm_sampler_params_set_top_k(sampler, topK), "set_top_k")
        try Self.check(litert_lm_sampler_params_set_top_p(sampler, 0.95), "set_top_p")
        try Self.check(
            litert_lm_sampler_params_set_temperature(sampler, Float(temperature)),
            "set_temperature"
        )

        var sessionConfig: OpaquePointer?
        try Self.check(
            litert_lm_session_config_create(&sessionConfig),
            "litert_lm_session_config_create"
        )
        guard let sessionConfig else {
            throw GemmaError.engineFailed("session config creation returned null")
        }
        defer { litert_lm_session_config_delete(sessionConfig) }

        try Self.check(
            litert_lm_session_config_set_sampler_params(sessionConfig, sampler),
            "set_sampler_params"
        )
        try Self.check(
            litert_lm_session_config_set_max_output_tokens(sessionConfig, Int32(maxTokens)),
            "set_max_output_tokens"
        )

        var thinkingConfig: OpaquePointer?
        try Self.check(
            litert_lm_thinking_config_create(&thinkingConfig),
            "litert_lm_thinking_config_create"
        )
        guard let thinkingConfig else {
            throw GemmaError.engineFailed("thinking config creation returned null")
        }
        defer { litert_lm_thinking_config_delete(thinkingConfig) }

        try Self.check(
            litert_lm_thinking_config_set_enable_thinking(thinkingConfig, false),
            "set_enable_thinking"
        )

        var convConfig: OpaquePointer?
        try Self.check(
            litert_lm_conversation_config_create(&convConfig),
            "litert_lm_conversation_config_create"
        )
        guard let convConfig else {
            throw GemmaError.engineFailed("conversation config creation returned null")
        }
        defer { litert_lm_conversation_config_delete(convConfig) }

        try Self.check(
            litert_lm_conversation_config_set_session_config(convConfig, sessionConfig),
            "set_session_config"
        )
        try Self.check(
            litert_lm_conversation_config_set_thinking_config(convConfig, thinkingConfig),
            "set_thinking_config"
        )

        if let systemJSON = prepared.systemContentsJSON {
            try Self.check(
                litert_lm_conversation_config_set_system_message(convConfig, systemJSON),
                "set_system_message"
            )
        }
        if let toolsJSON = prepared.toolsJSON {
            try Self.check(
                litert_lm_conversation_config_set_tools(convConfig, toolsJSON),
                "set_tools"
            )
        }
        if let historyJSON = prepared.historyMessagesJSON {
            try Self.check(
                litert_lm_conversation_config_set_messages(convConfig, historyJSON),
                "set_messages"
            )
        }

        var conv: OpaquePointer?
        let status = litert_lm_conversation_create(engine, convConfig, &conv)
        guard status == kLiteRtLmStatusOk, let conv else {
            let err = Self.lastError("litert_lm_conversation_create", status)
            if Self.isContextExhausted(status: status, message: err) {
                throw GemmaError.contextTooLong(err)
            }
            throw GemmaError.engineFailed(err)
        }
        return conv
    }

    // MARK: - C Stream Callback

    private static let streamCallback: LiteRtLmStreamCallback = { userData, chunk in
        guard let userData, let chunk else { return }
        let ctx = Unmanaged<StreamContext>.fromOpaque(userData).takeUnretainedValue()

        var isFinal = false
        _ = litert_lm_stream_chunk_is_final(chunk, &isFinal)

        var errPtr: UnsafePointer<CChar>?
        _ = litert_lm_stream_chunk_get_error(chunk, &errPtr)
        let errStr = errPtr.map { String(cString: $0) }

        var statusCode: LiteRtLmStatusCode = kLiteRtLmStatusOk
        _ = litert_lm_stream_chunk_get_status_code(chunk, &statusCode)

        if isFinal {
            var reasonPtr: UnsafePointer<CChar>?
            _ = litert_lm_stream_chunk_get_finish_reason(chunk, &reasonPtr)
            let reasonStr = reasonPtr.map { String(cString: $0) }

            ctx.lock.lock()
            ctx.didReceiveTerminal = true
            ctx.rawFinishReason = reasonStr
            if let errStr {
                ctx.streamErrorMessage = errStr
                ctx.streamStatusCode = statusCode
            }
            ctx.lock.unlock()

            if ctx.markFinishedOnce() {
                ctx.doneSemaphore.signal()
                Unmanaged<StreamContext>.fromOpaque(userData).release()
            }
            return
        }

        if let errStr {
            ctx.lock.lock()
            ctx.streamErrorMessage = errStr
            ctx.streamStatusCode = statusCode
            ctx.lock.unlock()
            return
        }

        var textPtr: UnsafePointer<CChar>?
        guard litert_lm_stream_chunk_get_text(chunk, &textPtr) == kLiteRtLmStatusOk,
              let textPtr
        else {
            return
        }
        let rawJSON = String(cString: textPtr)
        guard let data = rawJSON.data(using: .utf8),
              let msgDict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return
        }

        var deltaText = ""
        if let contentArray = msgDict["content"] as? [[String: Any]] {
            for item in contentArray {
                if (item["type"] as? String) == "text", let t = item["text"] as? String {
                    deltaText += t
                }
            }
        }

        var parsedToolCalls: [GemmaToolCall] = []
        var rejectedCount = 0
        var incompleteReason: String?

        if let tcArray = msgDict["tool_calls"] as? [[String: Any]] {
            for (offset, tc) in tcArray.enumerated() {
                guard let fn = tc["function"] as? [String: Any],
                      let name = fn["name"] as? String,
                      !name.isEmpty
                else {
                    incompleteReason = "tool_call missing function name"
                    break
                }
                guard ctx.declaredToolNames.contains(name) else {
                    rejectedCount += 1
                    continue
                }
                let argsJSON: String
                if let argsObj = fn["arguments"] as? [String: Any],
                   let encoded = try? GemmaEngine.encodeJSON(argsObj)
                {
                    argsJSON = encoded
                } else if let argsStr = fn["arguments"] as? String,
                          let d = argsStr.data(using: .utf8),
                          let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                          let encoded = try? GemmaEngine.encodeJSON(obj)
                {
                    argsJSON = encoded
                } else {
                    incompleteReason = "tool_call '\(name)' has invalid/incomplete arguments"
                    break
                }
                let rawID = (tc["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let callID = (rawID != nil && !rawID!.isEmpty) ? rawID! : "call_\(offset)"
                parsedToolCalls.append(GemmaToolCall(id: callID, name: name, argumentsJSON: argsJSON))
            }
        }

        var shouldCancelLoop = false
        ctx.lock.lock()
        if !deltaText.isEmpty {
            ctx.fullText += deltaText
            ctx.chunks.append(deltaText)
            if !ctx.repetitionLoopDetected && GemmaEngine.hasRepetitionLoop(ctx.chunks) {
                ctx.repetitionLoopDetected = true
                if !ctx.cancelRequested {
                    ctx.cancelRequested = true
                    shouldCancelLoop = true
                }
            }
        }
        if rejectedCount > 0 {
            ctx.rejectedTools += rejectedCount
        }
        if let incompleteReason, ctx.incompleteToolCallReason == nil {
            ctx.incompleteToolCallReason = incompleteReason
        }
        if !parsedToolCalls.isEmpty {
            ctx.toolCalls.append(contentsOf: parsedToolCalls)
        }
        ctx.lock.unlock()

        if !deltaText.isEmpty {
            ctx.onChunk?(deltaText)
        }
        if shouldCancelLoop {
            // Allowed by engine.h: non-final callback may cancel the active stream directly.
            _ = litert_lm_conversation_cancel_process(ctx.conversationHandle)
        }
    }

    // MARK: - Benchmark & Token Count Helpers

    private struct BenchmarkStats {
        let prefillTokens: Int
        let decodeTokens: Int
        let promptUs: Int64
        let decodeUs: Int64
        let window: Int
    }

    private static func readBenchmarkStats(
        conversation: OpaquePointer,
        fallbackWindow: Int
    ) -> BenchmarkStats {
        var info: OpaquePointer?
        guard litert_lm_conversation_get_benchmark_info(conversation, &info) == kLiteRtLmStatusOk,
              let info
        else {
            return BenchmarkStats(
                prefillTokens: 0,
                decodeTokens: 0,
                promptUs: -1,
                decodeUs: -1,
                window: fallbackWindow
            )
        }
        defer { litert_lm_benchmark_info_delete(info) }

        var numPrefill: Int = 0
        var numDecode: Int = 0
        _ = litert_lm_benchmark_info_get_num_prefill_turns(info, &numPrefill)
        _ = litert_lm_benchmark_info_get_num_decode_turns(info, &numDecode)

        var prefillTokens: Int = 0
        var prefillTps: Double = 0
        if numPrefill > 0 {
            let lastIdx = numPrefill - 1
            _ = litert_lm_benchmark_info_get_prefill_token_count_at(info, lastIdx, &prefillTokens)
            _ = litert_lm_benchmark_info_get_prefill_tokens_per_sec_at(info, lastIdx, &prefillTps)
        }

        var decodeTokens: Int = 0
        var decodeTps: Double = 0
        if numDecode > 0 {
            let lastIdx = numDecode - 1
            _ = litert_lm_benchmark_info_get_decode_token_count_at(info, lastIdx, &decodeTokens)
            _ = litert_lm_benchmark_info_get_decode_tokens_per_sec_at(info, lastIdx, &decodeTps)
        }

        let promptUs: Int64 = prefillTps > 0
            ? Int64((Double(prefillTokens) / prefillTps) * 1_000_000.0)
            : -1
        let decodeUs: Int64 = decodeTps > 0
            ? Int64((Double(decodeTokens) / decodeTps) * 1_000_000.0)
            : -1

        var reportedWindow: Int32 = 0
        _ = litert_lm_benchmark_info_get_max_num_tokens(info, &reportedWindow)
        let window = reportedWindow > 0 ? Int(reportedWindow) : fallbackWindow

        return BenchmarkStats(
            prefillTokens: prefillTokens,
            decodeTokens: decodeTokens,
            promptUs: promptUs,
            decodeUs: decodeUs,
            window: window
        )
    }

    private static func readTokenCount(conversation: OpaquePointer) -> Int {
        var count: Int = 0
        guard litert_lm_conversation_get_token_count(conversation, &count) == kLiteRtLmStatusOk else {
            return 0
        }
        return count
    }

    // MARK: - Cache Directory & Error Helpers

    private static func makeCacheDir(modelURL: URL, backend: GemmaBackend, window: Int) -> String {
        let rev = artifactRevisionTag(for: modelURL)
        let folderName = "\(rev)-sdk\(GemmaEngine.sdkVersionTag)-c\(GemmaEngine.prefillChunkSize)-\(backend.rawValue)-w\(window)"
        let baseURL =
            FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let dirURL = baseURL
            .appendingPathComponent("GemmaRuntimeCache", isDirectory: true)
            .appendingPathComponent(folderName, isDirectory: true)
        try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        return dirURL.path
    }

    private static func artifactRevisionTag(for modelURL: URL) -> String {
        let completeJSON = modelURL.deletingLastPathComponent().appendingPathComponent(".complete.json")
        if let data = try? Data(contentsOf: completeJSON),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let rev = obj["revision"] as? String,
           !rev.isEmpty
        {
            return String(rev.prefix(12))
        }
        let attrs = (try? FileManager.default.attributesOfItem(atPath: modelURL.path)) ?? [:]
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let fingerprint = "\(modelURL.lastPathComponent)|\(size)|\(Int64(mtime))"
        let digest = SHA256.hash(data: Data(fingerprint.utf8))
        return digest.prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    private static func check(_ status: LiteRtLmStatusCode, _ op: String) throws {
        guard status == kLiteRtLmStatusOk else {
            throw GemmaError.engineFailed(lastError(op, status))
        }
    }

    private static func lastError(_ op: String, _ status: LiteRtLmStatusCode) -> String {
        if let msgPtr = litert_lm_get_last_error_message() {
            let msg = String(cString: msgPtr)
            if !msg.isEmpty {
                return "\(op) (status=\(status.rawValue)): \(msg)"
            }
        }
        return "\(op) failed (status=\(status.rawValue))"
    }

    private static func isContextExhausted(status: LiteRtLmStatusCode, message: String) -> Bool {
        if status == kLiteRtLmStatusResourceExhausted {
            return true
        }
        let lower = message.lowercased()
        return lower.contains("max_num_tokens")
            || lower.contains("max_tokens")
            || lower.contains("context")
            || lower.contains("kv cache")
            || lower.contains("exceed")
    }
}
