import CryptoKit
import Foundation

// MARK: - Public Errors

public enum GemmaError: Error, LocalizedError, Equatable, Sendable {
    case invalidArgument(String)
    case invalidWindow(Int)
    case invalidMessages(String)
    case invalidTools(String)
    case modelNotFound(String)
    case contextTooLong(String)
    case cancelled
    case interrupted(String)
    case emptyOutput
    case incompleteOutput(String)
    case incompleteToolCall(String)
    case toolRejected(String)
    case repetitionLoop
    case engineFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidArgument(let msg): return "invalid_argument: \(msg)"
        case .invalidWindow(let w): return "invalid_window: \(w) (must be within 1...\(GemmaEngine.maxProductionWindow))"
        case .invalidMessages(let msg): return "invalid_messages: \(msg)"
        case .invalidTools(let msg): return "invalid_tools: \(msg)"
        case .modelNotFound(let msg): return "model_not_found: \(msg)"
        case .contextTooLong(let msg): return "context_too_long: \(msg)"
        case .cancelled: return "cancelled"
        case .interrupted(let msg): return "interrupted: \(msg)"
        case .emptyOutput: return "empty_output"
        case .incompleteOutput(let msg): return "incomplete_output: \(msg)"
        case .incompleteToolCall(let msg): return "incomplete_tool_call: \(msg)"
        case .toolRejected(let msg): return "tool_rejected: \(msg)"
        case .repetitionLoop: return "repetition_loop"
        case .engineFailed(let msg): return "engine_failed: \(msg)"
        }
    }
}

// MARK: - Public Types

public enum GemmaBackend: String, Sendable, Equatable {
    case cpu
    case gpu
}

public enum GemmaRole: String, Sendable, Equatable {
    case system
    case user
    case assistant
    case tool
}

public struct GemmaTool: Sendable, Equatable {
    public let name: String
    public let description: String
    public let parametersJSON: String

    public init(name: String, description: String = "", parametersJSON: String = "{}") {
        self.name = name
        self.description = description
        self.parametersJSON = parametersJSON
    }
}

public struct GemmaToolCall: Sendable, Equatable {
    public let id: String
    public let name: String
    public let argumentsJSON: String

    public init(id: String, name: String, argumentsJSON: String) {
        self.id = id
        self.name = name
        self.argumentsJSON = argumentsJSON
    }

    public func argumentsObject() -> [String: Any]? {
        guard let data = argumentsJSON.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }
        return obj
    }
}

public enum GemmaPart: Sendable, Equatable {
    case text(String)
    case image(Data, mimeType: String = "image/jpeg")
    case audio(Data, mimeType: String = "audio/wav")
    case toolResponse(id: String, name: String, responseJSON: String)
}

public struct GemmaMessage: Sendable, Equatable {
    public let role: GemmaRole
    public let parts: [GemmaPart]
    public let toolCalls: [GemmaToolCall]

    public init(role: GemmaRole, text: String) {
        self.role = role
        self.parts = [.text(text)]
        self.toolCalls = []
    }

    public init(role: GemmaRole, parts: [GemmaPart], toolCalls: [GemmaToolCall] = []) {
        self.role = role
        self.parts = parts
        self.toolCalls = toolCalls
    }

    public init(toolResponseID id: String, name: String, responseJSON: String) {
        self.role = .tool
        self.parts = [.toolResponse(id: id, name: name, responseJSON: responseJSON)]
        self.toolCalls = []
    }
}

public enum GemmaFinishReason: String, Sendable, Equatable {
    case stop
    case length
    case toolCalls = "tool_calls"
    case context
    case cancelled
    case interrupted
    case incomplete

    /// Telemetry stop code matching Section 5:
    /// 0 = no terminal/incomplete, 1 = normal, 2 = truncated, 3 = cancelled, 4 = interrupted.
    public var telemetryStopCode: Int {
        switch self {
        case .incomplete: return 0
        case .stop, .toolCalls: return 1
        case .length, .context: return 2
        case .cancelled: return 3
        case .interrupted: return 4
        }
    }
}

public struct GemmaReply: Sendable, Equatable {
    public let text: String
    public let finishReason: GemmaFinishReason
    public let toolCalls: [GemmaToolCall]
    public let inputTokens: Int
    public let cachedTokens: Int
    public let prefilledTokens: Int
    public let outputTokens: Int
    public let window: Int
    public let promptUs: Int64
    public let decodeUs: Int64
    public let rejectedTools: Int
    public let recoveredTools: Int

    public init(
        text: String,
        finishReason: GemmaFinishReason,
        toolCalls: [GemmaToolCall] = [],
        inputTokens: Int = 0,
        cachedTokens: Int = 0,
        prefilledTokens: Int = 0,
        outputTokens: Int = 0,
        window: Int = 0,
        promptUs: Int64 = -1,
        decodeUs: Int64 = -1,
        rejectedTools: Int = 0,
        recoveredTools: Int = 0
    ) {
        self.text = text
        self.finishReason = finishReason
        self.toolCalls = toolCalls
        self.inputTokens = inputTokens
        self.cachedTokens = cachedTokens
        self.prefilledTokens = prefilledTokens
        self.outputTokens = outputTokens
        self.window = window
        self.promptUs = promptUs
        self.decodeUs = decodeUs
        self.rejectedTools = rejectedTools
        self.recoveredTools = recoveredTools
    }
}

// MARK: - Prepared Turn (Validated & Normalized)

public struct PreparedTurn {
    public let systemContentsJSON: String?
    public let systemText: String?
    public let toolsJSON: String?
    public let declaredToolNames: Set<String>
    public let historyMessagesJSON: String?
    public let lastMessageJSON: String
    public let hasMedia: Bool
    public let lastRoleIsUser: Bool

    internal let toolsCanonical: [[String: Any]]
    internal let prefixForSignature: [[String: Any]]
    internal let lastMessageObject: [String: Any]
}

// MARK: - GemmaEngine

public final class GemmaEngine: @unchecked Sendable {
    public static let maxProductionWindow = 32_000
    public static let defaultModelFilename = "gemma-4-E2B-it.litertlm"
    public static let sdkVersionTag = "0.21.0"
    public static let prefillChunkSize = 128
    public static let cpuThreadCount = 4

    private let impl: SmallBatchEngine
    public let backend: GemmaBackend
    public let configuredWindow: Int
    public let allowBenchmarkWindow: Bool

    /// Production initializer.
    /// Rejects `window` outside `1...32000` before allocating any native resources.
    /// Defaults to CPU on iOS unless `FP_GEMMA_METAL=1` is set in process environment.
    public convenience init(
        directory: URL,
        window: Int = GemmaEngine.maxProductionWindow,
        maxSessions: Int = 2
    ) throws {
        try Self.validateWindow(window, allowBenchmarkWindow: false)
        let resolvedBackend = Self.resolveDefaultBackend()
        let resolvedResidency = Self.resolveDefaultResidency()
        let modelURL = try Self.resolveModelURL(from: directory)
        try self.init(
            modelURL: modelURL,
            window: window,
            backend: resolvedBackend,
            residency: resolvedResidency,
            maxSessions: maxSessions,
            allowBenchmarkWindow: false
        )
    }

    /// Benchmark / SPI initializer allowing explicit backend, residency, and optional >32K window.
    public init(
        modelURL: URL,
        window: Int,
        backend: GemmaBackend,
        residency: Bool? = nil,
        maxSessions: Int = 2,
        allowBenchmarkWindow: Bool = false
    ) throws {
        try Self.validateWindow(window, allowBenchmarkWindow: allowBenchmarkWindow)
        let resolvedURL = try Self.resolveModelURL(from: modelURL)
        self.backend = backend
        self.configuredWindow = window
        self.allowBenchmarkWindow = allowBenchmarkWindow
        self.impl = try SmallBatchEngine(
            modelURL: resolvedURL,
            window: window,
            backend: backend,
            residency: residency,
            maxSessions: maxSessions
        )
    }

    public func generate(
        messages: [GemmaMessage],
        tools: [GemmaTool] = [],
        maxTokens: Int,
        temperature: Double = 0.7,
        sessionID: String? = nil,
        shouldContinue: (@Sendable () -> Bool)? = nil,
        onChunk: (@Sendable (String) -> Void)? = nil
    ) throws -> GemmaReply {
        try Self.validateGenerationParameters(
            window: configuredWindow,
            maxTokens: maxTokens,
            temperature: temperature,
            allowBenchmarkWindow: allowBenchmarkWindow
        )
        let prepared = try Self.prepareTurn(messages: messages, tools: tools)
        return try impl.generate(
            prepared: prepared,
            maxTokens: maxTokens,
            temperature: temperature,
            sessionID: sessionID,
            shouldContinue: shouldContinue,
            onChunk: onChunk
        )
    }

    public func discardConversation() {
        impl.discardAllConversations()
    }

    public func discardConversation(sessionID: String) {
        impl.discardConversation(sessionID: sessionID)
    }

    public func setMaxSessions(_ count: Int) {
        impl.setMaxSessions(count)
    }

    public func close() {
        impl.close()
    }

    // MARK: - Environment Resolution

    public static func resolveDefaultBackend(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> GemmaBackend {
        #if os(iOS)
        if environment["FP_GEMMA_METAL"] == "1" {
            return .gpu
        }
        return .cpu
        #else
        if environment["FP_GEMMA_METAL"] == "0" {
            return .cpu
        }
        return .gpu
        #endif
    }

    public static func resolveDefaultResidency(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool? {
        guard let raw = environment["FP_GEMMA_RESIDENCY"] else { return nil }
        if raw == "1" { return true }
        if raw == "0" { return false }
        return nil
    }

    public static func resolveModelURL(from url: URL) throws -> URL {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw GemmaError.modelNotFound("Path does not exist: \(url.path)")
        }
        if !isDir.boolValue {
            return url
        }
        let defaultFile = url.appendingPathComponent(defaultModelFilename)
        if fm.fileExists(atPath: defaultFile.path, isDirectory: &isDir), !isDir.boolValue {
            return defaultFile
        }
        let entries = (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
        let litertFiles = entries.filter { $0.pathExtension.lowercased() == "litertlm" }
        if litertFiles.count == 1 {
            return litertFiles[0]
        }
        throw GemmaError.modelNotFound("No unique .litertlm file found in \(url.path)")
    }

    // MARK: - Validation

    public static func validateWindow(_ window: Int, allowBenchmarkWindow: Bool = false) throws {
        if allowBenchmarkWindow {
            guard window > 0 else {
                throw GemmaError.invalidWindow(window)
            }
        } else {
            guard window >= 1 && window <= maxProductionWindow else {
                throw GemmaError.invalidWindow(window)
            }
        }
    }

    public static func validateGenerationParameters(
        window: Int,
        maxTokens: Int,
        temperature: Double,
        allowBenchmarkWindow: Bool = false
    ) throws {
        try validateWindow(window, allowBenchmarkWindow: allowBenchmarkWindow)
        guard maxTokens > 0 else {
            throw GemmaError.invalidArgument("maxTokens must be positive, got \(maxTokens)")
        }
        if allowBenchmarkWindow {
            guard maxTokens < window else {
                throw GemmaError.invalidArgument("maxTokens (\(maxTokens)) must be < window (\(window))")
            }
        } else {
            guard maxTokens < maxProductionWindow else {
                throw GemmaError.invalidArgument(
                    "maxTokens (\(maxTokens)) must be < \(maxProductionWindow)"
                )
            }
        }
        guard temperature.isFinite else {
            throw GemmaError.invalidArgument("temperature must be finite, got \(temperature)")
        }
    }

    public static func prepareTurn(
        messages: [GemmaMessage],
        tools: [GemmaTool]
    ) throws -> PreparedTurn {
        guard !messages.isEmpty else {
            throw GemmaError.invalidMessages("messages must not be empty")
        }

        // 1. Validate declared tools (unique non-empty names, valid JSON object schemas)
        var declaredToolNames = Set<String>()
        var toolsCanonical: [[String: Any]] = []
        for tool in tools {
            let trimmedName = tool.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedName.isEmpty, trimmedName == tool.name else {
                throw GemmaError.invalidTools("tool name must be non-empty without surrounding whitespace")
            }
            guard declaredToolNames.insert(tool.name).inserted else {
                throw GemmaError.invalidTools("duplicate tool name: \(tool.name)")
            }
            guard let paramData = tool.parametersJSON.data(using: .utf8),
                  let paramObj = try? JSONSerialization.jsonObject(with: paramData) as? [String: Any]
            else {
                throw GemmaError.invalidTools("tool '\(tool.name)' parametersJSON must be a JSON object")
            }
            let fnDict: [String: Any] = [
                "name": tool.name,
                "description": tool.description,
                "parameters": paramObj,
            ]
            toolsCanonical.append([
                "type": "function",
                "function": fnDict,
            ])
        }

        // 2. Extract leading system messages (merged in order); reject non-leading system messages.
        var systemParts: [String] = []
        var idx = 0
        while idx < messages.count && messages[idx].role == .system {
            let msg = messages[idx]
            guard msg.toolCalls.isEmpty else {
                throw GemmaError.invalidMessages("system message cannot contain toolCalls")
            }
            guard !msg.parts.isEmpty else {
                throw GemmaError.invalidMessages("system message must not be empty")
            }
            for part in msg.parts {
                switch part {
                case .text(let s):
                    if !s.isEmpty {
                        systemParts.append(s)
                    }
                default:
                    throw GemmaError.invalidMessages("system message may only contain text parts")
                }
            }
            idx += 1
        }
        let nonSystemMessages = Array(messages[idx...])
        guard !nonSystemMessages.isEmpty else {
            throw GemmaError.invalidMessages("at least one non-system message is required")
        }

        // 3. Validate message structure, roles, media, and strict tool_calls <-> tool_response pairing.
        var hasMedia = false
        var normalizedMessages: [[String: Any]] = []

        // Pending tool calls from the immediately preceding assistant message: id -> toolName
        var pendingToolCalls: [String: String] = [:]
        var answeredToolCallIDs = Set<String>()
        var pendingToolResponseParts: [[String: Any]] = []

        func flushPendingToolResponses() throws {
            guard !pendingToolResponseParts.isEmpty else { return }
            guard pendingToolCalls.isEmpty else {
                let missing = pendingToolCalls.keys.sorted().joined(separator: ", ")
                throw GemmaError.invalidMessages("unbalanced tool_calls missing tool_response for: \(missing)")
            }
            normalizedMessages.append([
                "role": "tool",
                "content": pendingToolResponseParts,
            ])
            pendingToolResponseParts.removeAll()
            answeredToolCallIDs.removeAll()
        }

        for msg in nonSystemMessages {
            switch msg.role {
            case .system:
                throw GemmaError.invalidMessages("system messages are only allowed at the beginning")

            case .user:
                try flushPendingToolResponses()
                guard pendingToolCalls.isEmpty else {
                    let missing = pendingToolCalls.keys.sorted().joined(separator: ", ")
                    throw GemmaError.invalidMessages("user message arrived with unanswered tool_calls: \(missing)")
                }
                guard msg.toolCalls.isEmpty else {
                    throw GemmaError.invalidMessages("user message cannot contain toolCalls")
                }
                guard !msg.parts.isEmpty else {
                    throw GemmaError.invalidMessages("user message must not be empty")
                }
                var contentArray: [[String: Any]] = []
                for part in msg.parts {
                    switch part {
                    case .text(let s):
                        if !s.isEmpty {
                            contentArray.append(["type": "text", "text": s])
                        }
                    case .image(let data, _):
                        guard !data.isEmpty else {
                            throw GemmaError.invalidMessages("image part data must not be empty")
                        }
                        hasMedia = true
                        contentArray.append(["type": "image", "blob": data.base64EncodedString()])
                    case .audio(let data, _):
                        guard !data.isEmpty else {
                            throw GemmaError.invalidMessages("audio part data must not be empty")
                        }
                        hasMedia = true
                        contentArray.append(["type": "audio", "blob": data.base64EncodedString()])
                    case .toolResponse:
                        throw GemmaError.invalidMessages("tool_response is not allowed in user messages")
                    }
                }
                guard !contentArray.isEmpty else {
                    throw GemmaError.invalidMessages("user message has no non-empty content parts")
                }
                normalizedMessages.append([
                    "role": "user",
                    "content": contentArray,
                ])

            case .assistant:
                try flushPendingToolResponses()
                guard pendingToolCalls.isEmpty else {
                    let missing = pendingToolCalls.keys.sorted().joined(separator: ", ")
                    throw GemmaError.invalidMessages("assistant message arrived with unanswered tool_calls: \(missing)")
                }
                var contentArray: [[String: Any]] = []
                for part in msg.parts {
                    switch part {
                    case .text(let s):
                        if !s.isEmpty {
                            contentArray.append(["type": "text", "text": s])
                        }
                    case .image, .audio, .toolResponse:
                        throw GemmaError.invalidMessages("assistant message may only contain text parts and toolCalls")
                    }
                }
                var toolCallsArray: [[String: Any]] = []
                var seenInTurn = Set<String>()
                for tc in msg.toolCalls {
                    let tcID = tc.id.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !tcID.isEmpty else {
                        throw GemmaError.invalidMessages("tool_call id must not be empty")
                    }
                    guard seenInTurn.insert(tc.id).inserted else {
                        throw GemmaError.invalidMessages("duplicate tool_call id '\(tc.id)' in assistant turn")
                    }
                    guard declaredToolNames.contains(tc.name) else {
                        throw GemmaError.invalidMessages("tool_call '\(tc.name)' is not in declared tools")
                    }
                    guard let argObj = tc.argumentsObject() else {
                        throw GemmaError.invalidMessages("tool_call '\(tc.name)' arguments must be a valid JSON object")
                    }
                    pendingToolCalls[tc.id] = tc.name
                    toolCallsArray.append([
                        "id": tc.id,
                        "type": "function",
                        "function": [
                            "name": tc.name,
                            "arguments": argObj,
                        ],
                    ])
                }
                guard !contentArray.isEmpty || !toolCallsArray.isEmpty else {
                    throw GemmaError.invalidMessages("assistant message must have text or toolCalls")
                }
                var dict: [String: Any] = ["role": "assistant"]
                if !contentArray.isEmpty {
                    dict["content"] = contentArray
                }
                if !toolCallsArray.isEmpty {
                    dict["tool_calls"] = toolCallsArray
                }
                normalizedMessages.append(dict)

            case .tool:
                guard msg.toolCalls.isEmpty else {
                    throw GemmaError.invalidMessages("tool message cannot contain toolCalls")
                }
                guard !msg.parts.isEmpty else {
                    throw GemmaError.invalidMessages("tool message must not be empty")
                }
                for part in msg.parts {
                    switch part {
                    case .toolResponse(let id, let name, let responseJSON):
                        let trimmedID = id.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmedID.isEmpty else {
                            throw GemmaError.invalidMessages("tool_response id must not be empty")
                        }
                        if answeredToolCallIDs.contains(id) {
                            throw GemmaError.invalidMessages("duplicate tool_response for id '\(id)'")
                        }
                        guard let expectedName = pendingToolCalls.removeValue(forKey: id) else {
                            throw GemmaError.invalidMessages("orphan tool_response id '\(id)' has no matching preceding tool_call")
                        }
                        if !name.isEmpty && name != expectedName {
                            throw GemmaError.invalidMessages("tool_response name '\(name)' does not match tool_call '\(expectedName)' for id '\(id)'")
                        }
                        let resolvedName = name.isEmpty ? expectedName : name
                        let responseValue: Any
                        if let data = responseJSON.data(using: .utf8),
                           let parsed = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
                        {
                            responseValue = parsed
                        } else {
                            responseValue = responseJSON
                        }
                        answeredToolCallIDs.insert(id)
                        pendingToolResponseParts.append([
                            "type": "tool_response",
                            "id": id,
                            "name": resolvedName,
                            "response": responseValue,
                        ])
                    default:
                        throw GemmaError.invalidMessages("tool message may only contain toolResponse parts")
                    }
                }
            }
        }

        // Flush any trailing tool responses and verify all tool calls are balanced.
        try flushPendingToolResponses()
        guard pendingToolCalls.isEmpty else {
            let missing = pendingToolCalls.keys.sorted().joined(separator: ", ")
            throw GemmaError.invalidMessages("unbalanced tool_calls at end of conversation: \(missing)")
        }

        guard let lastMessageObj = normalizedMessages.last else {
            throw GemmaError.invalidMessages("normalized messages cannot be empty")
        }
        let lastRole = lastMessageObj["role"] as? String ?? ""
        guard lastRole == "user" || lastRole == "tool" else {
            throw GemmaError.invalidMessages("last message must have role 'user' or 'tool', got '\(lastRole)'")
        }

        let historyObjects = Array(normalizedMessages.dropLast())

        let mergedSystemText: String? = systemParts.isEmpty ? nil : systemParts.joined(separator: "\n\n")
        let systemContentsJSON: String?
        if let sys = mergedSystemText {
            systemContentsJSON = try encodeJSON([["type": "text", "text": sys]])
        } else {
            systemContentsJSON = nil
        }

        let toolsJSON: String? = toolsCanonical.isEmpty ? nil : try encodeJSON(toolsCanonical)
        let historyJSON: String? = historyObjects.isEmpty ? nil : try encodeJSON(historyObjects)
        let lastMessageJSON = try encodeJSON(lastMessageObj)

        var prefixForSignature: [[String: Any]] = []
        if let sys = mergedSystemText {
            prefixForSignature.append([
                "role": "system",
                "content": [["type": "text", "text": sys]],
            ])
        }
        prefixForSignature.append(contentsOf: historyObjects)

        return PreparedTurn(
            systemContentsJSON: systemContentsJSON,
            systemText: mergedSystemText,
            toolsJSON: toolsJSON,
            declaredToolNames: declaredToolNames,
            historyMessagesJSON: historyJSON,
            lastMessageJSON: lastMessageJSON,
            hasMedia: hasMedia,
            lastRoleIsUser: lastRole == "user",
            toolsCanonical: toolsCanonical,
            prefixForSignature: prefixForSignature,
            lastMessageObject: lastMessageObj
        )
    }

    // MARK: - Repetition Detection & Session Signature

    /// Detects 3 consecutive identical 6-chunk repeats.
    public static func hasRepetitionLoop(_ chunks: [String], chunkSize: Int = 6, repeats: Int = 3) -> Bool {
        let total = chunkSize * repeats
        guard chunkSize > 0, repeats >= 2, chunks.count >= total else { return false }
        let start = chunks.count - total
        let first = chunks[start..<(start + chunkSize)]
        for i in 1..<repeats {
            let s = start + i * chunkSize
            if !chunks[s..<(s + chunkSize)].elementsEqual(first) {
                return false
            }
        }
        return true
    }

    internal static func computeSessionSignature(
        owner: String,
        temperature: Double,
        maxTokens: Int,
        tools: [[String: Any]],
        prefix: [[String: Any]]
    ) throws -> String {
        let payload: [Any] = [owner, temperature, maxTokens, tools, prefix]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    internal static func encodeJSON(_ object: Any) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        guard let str = String(data: data, encoding: .utf8) else {
            throw GemmaError.invalidArgument("failed to encode UTF-8 JSON")
        }
        return str
    }
}
