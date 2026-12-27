import Foundation
import Network
#if canImport(GemmaRuntime)
import GemmaRuntime
#endif

/// In-process 127.0.0.1 OpenAI (`/v1/chat/completions`) and Anthropic (`/anthropic/v1/messages`)
/// streaming & non-streaming loopback gateway backed by `MlxSlotManager` + `GemmaRuntime`
/// (Issue #11 R5 §5 & §6).
final class MlxLoopbackServer {
  static let shared = MlxLoopbackServer()

  static let maxHeaderBytes = 65_536
  static let maxBodyBytes = 4 * 1024 * 1024
  static let maxKeepaliveComments = 30
  static let keepaliveIntervalSeconds: UInt64 = 20

  static var inferenceWired: Bool { MlxSlotManager.inferenceSupported }

  private let listenerQueue = DispatchQueue(label: "app.familypocket.mlx.loopback.net")
  private let stateLock = NSLock()
  private let startLock = NSLock()
  private var listener: NWListener?
  private(set) var port: Int = 0
  let authToken: String = UUID().uuidString.replacingOccurrences(of: "-", with: "")

  func startIfNeeded() -> (port: Int, token: String) {
    startLock.lock()
    defer { startLock.unlock() }

    stateLock.lock()
    if listener != nil, port > 0 {
      let existingPort = port
      stateLock.unlock()
      return (existingPort, authToken)
    }
    stateLock.unlock()

    do {
      let params = NWParameters.tcp
      params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
      let l = try NWListener(using: params)
      let sem = DispatchSemaphore(value: 0)
      let signalLock = NSLock()
      var didSignal = false
      var readyPort: UInt16?
      let signalOnce = {
        signalLock.lock()
        let shouldSignal = !didSignal
        didSignal = true
        signalLock.unlock()
        if shouldSignal { sem.signal() }
      }
      l.stateUpdateHandler = { [weak self, weak l] state in
        guard let l else { return }
        switch state {
        case .ready:
          signalLock.lock()
          readyPort = l.port?.rawValue
          signalLock.unlock()
          signalOnce()
        case .failed, .cancelled:
          signalLock.lock()
          readyPort = nil
          signalLock.unlock()
          self?.stateLock.lock()
          if self?.listener === l {
            self?.listener = nil
            self?.port = 0
          }
          self?.stateLock.unlock()
          signalOnce()
        default:
          break
        }
      }
      l.newConnectionHandler = { [weak self] conn in
        self?.handleConnection(conn)
      }
      l.start(queue: listenerQueue)
      let finished = sem.wait(timeout: .now() + 2.0) == .success

      signalLock.lock()
      let bound = readyPort
      signalLock.unlock()
      if finished, let bound {
        stateLock.lock()
        listener = l
        port = Int(bound)
        stateLock.unlock()
        return (Int(bound), authToken)
      }

      l.stateUpdateHandler = nil
      l.newConnectionHandler = nil
      l.cancel()
      stateLock.lock()
      if listener === l {
        listener = nil
        port = 0
      }
      stateLock.unlock()
      return (0, authToken)
    } catch {
      stateLock.lock()
      port = 0
      stateLock.unlock()
      return (0, authToken)
    }
  }

  /// Detects 3 consecutive repeated 6-grams to prevent local quantized model repetition loops.
  static func hasRepetitionLoop(_ tokens: [String], ngram: Int = 6, repeats: Int = 3) -> Bool {
    guard tokens.count >= ngram * repeats else { return false }
    let tail = tokens.suffix(ngram * repeats)
    let first = Array(tail.prefix(ngram))
    for i in 1..<repeats {
      let start = i * ngram
      let slice = Array(tail[tail.index(tail.startIndex, offsetBy: start)..<tail.index(tail.startIndex, offsetBy: start + ngram)])
      if slice != first { return false }
    }
    return true
  }

  private func handleConnection(_ conn: NWConnection) {
    conn.start(queue: listenerQueue)
    receiveFullRequest(conn, buffer: Data())
  }

  private func receiveFullRequest(_ conn: NWConnection, buffer: Data) {
    conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
      guard let self else { conn.cancel(); return }
      var acc = buffer
      if let data, !data.isEmpty { acc.append(data) }

      let sepData = Data("\r\n\r\n".utf8)
      if let sep = acc.range(of: sepData) {
        let headerBytes = acc[..<sep.lowerBound]
        if headerBytes.count > Self.maxHeaderBytes {
          self.sendControlledError(conn, status: "431 Request Header Fields Too Large", code: "context_too_long", message: "请求头过长。")
          return
        }
        guard let headerStr = String(data: headerBytes, encoding: .utf8) else {
          self.sendControlledError(conn, status: "400 Bad Request", code: "generation_failed", message: "无效请求头。")
          return
        }
        let framing = Self.parseFraming(headerStr)
        switch framing {
        case .invalid(let msg):
          self.sendControlledError(conn, status: "400 Bad Request", code: "generation_failed", message: msg)
          return
        case .tooLarge:
          self.sendControlledError(conn, status: "413 Payload Too Large", code: "context_too_long", message: "请求体超过 4 MiB 上限。")
          return
        case .valid(let expectedLen):
          let bodyStart = sep.upperBound
          let availableBody = acc.count - bodyStart
          if availableBody > Self.maxBodyBytes {
            self.sendControlledError(conn, status: "413 Payload Too Large", code: "context_too_long", message: "请求体超过 4 MiB 上限。")
            return
          }
          if availableBody >= expectedLen {
            let bodyData = Data(acc[bodyStart..<(bodyStart + expectedLen)])
            self.routeRequest(headerStr: headerStr, bodyData: bodyData, on: conn)
            return
          }
          if isComplete || error != nil {
            self.sendControlledError(conn, status: "400 Bad Request", code: "incomplete", message: "请求体不完整。")
            return
          }
        }
      } else {
        if acc.count > Self.maxHeaderBytes {
          self.sendControlledError(conn, status: "431 Request Header Fields Too Large", code: "context_too_long", message: "请求头过长。")
          return
        }
        if isComplete || error != nil {
          conn.cancel()
          return
        }
      }
      self.receiveFullRequest(conn, buffer: acc)
    }
  }

  private enum FramingResult {
    case valid(Int)
    case tooLarge
    case invalid(String)
  }

  /// Strict HTTP framing parser: rejects Transfer-Encoding, duplicate/conflicting Content-Length,
  /// non-numeric/negative Content-Length, and payloads > 4 MiB.
  private static func parseFraming(_ headerStr: String) -> FramingResult {
    var contentLength: Int?
    for line in headerStr.components(separatedBy: "\r\n").dropFirst() {
      guard let colon = line.firstIndex(of: ":") else { continue }
      let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
      let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
      if name == "transfer-encoding" {
        return .invalid("不支持分块传输编码。")
      }
      if name == "content-length" {
        if contentLength != nil {
          return .invalid("重复的 Content-Length。")
        }
        guard !val.isEmpty, val.allSatisfy({ $0.isASCII && $0.isNumber }), let n = Int(val), n >= 0 else {
          return .invalid("无效的 Content-Length。")
        }
        if n > maxBodyBytes {
          return .tooLarge
        }
        contentLength = n
      }
    }
    return .valid(contentLength ?? 0)
  }

  private static func parseSessionHeader(_ headerLines: [String]) -> String? {
    var found: [String] = []
    for line in headerLines.dropFirst() {
      guard let colon = line.firstIndex(of: ":") else { continue }
      let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
      if name == "x-fp-session" {
        found.append(line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces))
      }
    }
    guard found.count == 1 else { return nil }
    let raw = found[0]
    guard raw.count >= 8 && raw.count <= 64 else { return nil }
    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
    guard raw.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
    return raw
  }

  private func routeRequest(headerStr: String, bodyData: Data, on conn: NWConnection) {
    let headerLines = headerStr.components(separatedBy: "\r\n")
    let reqLine = headerLines.first ?? ""
    let reqParts = reqLine.split(separator: " ")
    guard reqParts.count >= 2, reqParts[0] == "POST" else {
      sendControlledError(conn, status: "405 Method Not Allowed", code: "generation_failed", message: "仅支持 POST。")
      return
    }
    let path = String(reqParts[1])

    let authorized = headerLines.dropFirst().contains { line in
      guard let colon = line.firstIndex(of: ":") else { return false }
      let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
      let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
      if name == "authorization" && val == "Bearer \(authToken)" { return true }
      if name == "x-api-key" && val == authToken { return true }
      return false
    }
    guard authorized else {
      sendControlledError(conn, status: "401 Unauthorized", code: "generation_failed", message: "未授权的回环请求。")
      return
    }

    let isOpenAI = path == "/v1/chat/completions"
    let isAnthropic = path == "/anthropic/v1/messages"
    guard isOpenAI || isAnthropic else {
      sendControlledError(conn, status: "404 Not Found", code: "generation_failed", message: "未找到回环路由。")
      return
    }

    guard let json = (try? JSONSerialization.jsonObject(with: bodyData)) as? [String: Any] else {
      sendControlledError(conn, status: "400 Bad Request", code: "generation_failed", message: "请求体不是有效 JSON。")
      return
    }

    guard let modelName = json["model"] as? String, modelName == BrainSlot.gemma4_e2b.rawValue else {
      sendControlledError(conn, status: "400 Bad Request", code: "generation_failed", message: "模型与当前本地槽位不匹配。")
      return
    }

    let streamRequested = (json["stream"] as? Bool) ?? false
    let temperature = (json["temperature"] as? Double) ?? 0.7
    let defaultMaxTokens = isOpenAI ? 768 : 768
    let maxTokens = (json["max_tokens"] as? Int) ?? defaultMaxTokens

    #if canImport(GemmaRuntime)
    guard let parsed = Self.buildGemmaRequest(from: json, isAnthropic: isAnthropic) else {
      sendControlledError(conn, status: "400 Bad Request", code: "generation_failed", message: "消息或工具格式无效。")
      return
    }

    // Acquire unique execution lease BEFORE sending SSE headers!
    let leaseResult = MlxSlotManager.shared.acquireGenerationLease(expectedModel: modelName)
    let lease: UUID
    switch leaseResult {
    case .success(let id):
      lease = id
    case .failure(let err):
      sendControlledError(conn, status: "503 Service Unavailable", code: err.controlledCode, message: err.localizedDescription)
      return
    }

    // Session tag: only for text-only conversations ending with a user message.
    let rawSession = Self.parseSessionHeader(headerLines)
    let sessionID: String?
    if let rawSession, !parsed.hasMedia, parsed.messages.last?.role == .user {
      sessionID = (isAnthropic ? "assistant:" : "tavern:") + rawSession
    } else {
      sessionID = nil
    }

    let messageId = "msg_\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16))"

    let genTask = Task.detached(priority: .userInitiated) { [weak self] in
      guard let self else {
        MlxSlotManager.shared.releaseGenerationLease(lease)
        conn.cancel()
        return
      }
      defer {
        MlxSlotManager.shared.releaseGenerationLease(lease)
      }

      var hasSentFirstDelta = false
      var keepaliveTask: Task<Void, Never>?

      if streamRequested {
        self.sendSseHeaders(on: conn)
        if isAnthropic {
          self.sendSseEvent(on: conn, event: "message_start", payload: [
            "type": "message_start",
            "message": [
              "id": messageId,
              "type": "message",
              "role": "assistant",
              "model": modelName,
              "content": [],
              "stop_reason": NSNull(),
              "usage": ["input_tokens": 0, "output_tokens": 0],
            ],
          ])
          self.sendSseEvent(on: conn, event: "content_block_start", payload: [
            "type": "content_block_start",
            "index": 0,
            "content_block": ["type": "text", "text": ""],
          ])
        }
        // Send SSE keepalive comments every 20s (max 30) during prefill.
        keepaliveTask = Task.detached {
          for _ in 0..<Self.maxKeepaliveComments {
            try? await Task.sleep(nanoseconds: Self.keepaliveIntervalSeconds * 1_000_000_000)
            if Task.isCancelled || hasSentFirstDelta { break }
            self.sendRaw(on: conn, text: ": keepalive\n\n", closeAfter: false)
          }
        }
      }

      do {
        let result = try await MlxSlotManager.shared.generateChat(
          lease: lease,
          messages: parsed.messages,
          tools: parsed.tools,
          maxTokens: maxTokens,
          temperature: temperature,
          sessionID: sessionID
        ) { piece in
          hasSentFirstDelta = true
          keepaliveTask?.cancel()
          guard streamRequested, !piece.isEmpty else { return }
          if isAnthropic {
            self.sendSseEvent(on: conn, event: "content_block_delta", payload: [
              "type": "content_block_delta",
              "index": 0,
              "delta": ["type": "text_delta", "text": piece],
            ])
          } else {
            self.sendOpenAISseChunk(on: conn, id: messageId, model: modelName, delta: ["content": piece], finishReason: nil, usage: nil)
          }
        }
        keepaliveTask?.cancel()

        if streamRequested {
          if isAnthropic {
            self.sendSseEvent(on: conn, event: "content_block_stop", payload: [
              "type": "content_block_stop",
              "index": 0,
            ])
            for (idx, tc) in result.toolCalls.enumerated() {
              let blockIndex = idx + 1
              let tcId = (tc["id"] as? String) ?? "toolu_\(blockIndex)"
              let tcName = (tc["name"] as? String) ?? ""
              let tcArgs = tc["arguments"] ?? [:]
              let argsData = (try? JSONSerialization.data(withJSONObject: tcArgs)) ?? Data("{}".utf8)
              let argsJson = String(data: argsData, encoding: .utf8) ?? "{}"
              self.sendSseEvent(on: conn, event: "content_block_start", payload: [
                "type": "content_block_start",
                "index": blockIndex,
                "content_block": ["type": "tool_use", "id": tcId, "name": tcName, "input": [:]],
              ])
              self.sendSseEvent(on: conn, event: "content_block_delta", payload: [
                "type": "content_block_delta",
                "index": blockIndex,
                "delta": ["type": "input_json_delta", "partial_json": argsJson],
              ])
              self.sendSseEvent(on: conn, event: "content_block_stop", payload: [
                "type": "content_block_stop",
                "index": blockIndex,
              ])
            }
            let stopReason = result.toolCalls.isEmpty
              ? (result.finishReason == "length" ? "max_tokens" : "end_turn")
              : "tool_use"
            self.sendSseEvent(on: conn, event: "message_delta", payload: [
              "type": "message_delta",
              "delta": ["stop_reason": stopReason, "stop_sequence": NSNull()],
              "usage": [
                "input_tokens": result.inputTokens,
                "cache_read_input_tokens": result.cachedTokens,
                "output_tokens": result.outputTokens,
              ],
            ])
            self.sendSseEvent(on: conn, event: "message_stop", payload: ["type": "message_stop"])
            conn.send(content: Data(), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in conn.cancel() })
          } else {
            let openAiReason = result.toolCalls.isEmpty
              ? (result.finishReason == "length" ? "length" : "stop")
              : "tool_calls"
            self.sendOpenAISseChunk(
              on: conn,
              id: messageId,
              model: modelName,
              delta: [:],
              finishReason: openAiReason,
              usage: [
                "prompt_tokens": result.inputTokens,
                "completion_tokens": result.outputTokens,
                "total_tokens": result.inputTokens + result.outputTokens,
                "prompt_tokens_details": ["cached_tokens": result.cachedTokens],
              ]
            )
            self.sendRaw(on: conn, text: "data: [DONE]\n\n", closeAfter: true)
          }
        } else {
          if isAnthropic {
            var contentBlocks: [[String: Any]] = []
            if !result.text.isEmpty {
              contentBlocks.append(["type": "text", "text": result.text])
            }
            for tc in result.toolCalls {
              contentBlocks.append([
                "type": "tool_use",
                "id": tc["id"] ?? "toolu_1",
                "name": tc["name"] ?? "",
                "input": tc["arguments"] ?? [:],
              ])
            }
            let stopReason = result.toolCalls.isEmpty
              ? (result.finishReason == "length" ? "max_tokens" : "end_turn")
              : "tool_use"
            let payload: [String: Any] = [
              "id": messageId,
              "type": "message",
              "role": "assistant",
              "model": modelName,
              "content": contentBlocks,
              "stop_reason": stopReason,
              "usage": [
                "input_tokens": result.inputTokens,
                "cache_read_input_tokens": result.cachedTokens,
                "output_tokens": result.outputTokens,
              ],
            ]
            self.sendJsonResponse(conn, status: "200 OK", payload: payload)
          } else {
            let openAiReason = result.toolCalls.isEmpty
              ? (result.finishReason == "length" ? "length" : "stop")
              : "tool_calls"
            let payload: [String: Any] = [
              "id": messageId,
              "object": "chat.completion",
              "model": modelName,
              "choices": [[
                "index": 0,
                "message": ["role": "assistant", "content": result.text],
                "finish_reason": openAiReason,
              ]],
              "usage": [
                "prompt_tokens": result.inputTokens,
                "completion_tokens": result.outputTokens,
                "total_tokens": result.inputTokens + result.outputTokens,
              ],
            ]
            self.sendJsonResponse(conn, status: "200 OK", payload: payload)
          }
        }
      } catch let err as MlxGenerationError {
        keepaliveTask?.cancel()
        if streamRequested {
          self.sendSseEvent(on: conn, event: "error", payload: [
            "type": "error",
            "error": ["type": "overloaded_error", "code": err.controlledCode, "message": err.localizedDescription],
          ])
          conn.send(content: Data(), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in conn.cancel() })
        } else {
          self.sendControlledError(conn, status: "503 Service Unavailable", code: err.controlledCode, message: err.localizedDescription)
        }
      } catch {
        keepaliveTask?.cancel()
        if streamRequested {
          self.sendSseEvent(on: conn, event: "error", payload: [
            "type": "error",
            "error": ["type": "api_error", "code": "generation_failed", "message": "本机生成失败。"],
          ])
          conn.send(content: Data(), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in conn.cancel() })
        } else {
          self.sendControlledError(conn, status: "503 Service Unavailable", code: "generation_failed", message: "本机生成失败。")
        }
      }
    }

    MlxSlotManager.shared.registerInFlightTask(genTask)
    conn.stateUpdateHandler = { state in
      switch state {
      case .cancelled, .failed:
        MlxSlotManager.shared.cancelInFlight()
      default:
        break
      }
    }
    #else
    sendControlledError(conn, status: "503 Service Unavailable", code: "generation_failed", message: "本构建未接入 GemmaRuntime。")
    #endif
  }

  #if canImport(GemmaRuntime)
  private static func buildGemmaRequest(
    from json: [String: Any],
    isAnthropic: Bool
  ) -> (messages: [GemmaMessage], tools: [GemmaTool], hasMedia: Bool)? {
    var systemParts: [String] = []
    if let s = json["system"] as? String, !s.isEmpty {
      systemParts.append(s)
    } else if let arr = json["system"] as? [[String: Any]] {
      for item in arr {
        if let t = item["text"] as? String, !t.isEmpty { systemParts.append(t) }
      }
    }

    guard let rawMessages = json["messages"] as? [[String: Any]], !rawMessages.isEmpty else {
      return nil
    }

    var bodyMessages: [GemmaMessage] = []
    var hasMedia = false
    var toolNameByCallId: [String: String] = [:]

    for msg in rawMessages {
      guard let rawRole = msg["role"] as? String else { return nil }
      if rawRole == "system" || rawRole == "developer" {
        if let t = msg["content"] as? String, !t.isEmpty { systemParts.append(t) }
        continue
      }

      if rawRole == "tool" {
        let callId = (msg["tool_call_id"] as? String) ?? ""
        let name = (msg["name"] as? String) ?? toolNameByCallId[callId] ?? ""
        let contentStr = (msg["content"] as? String) ?? "{}"
        bodyMessages.append(GemmaMessage(toolResponseID: callId, name: name, responseJSON: contentStr))
        continue
      }

      let role: GemmaRole
      switch rawRole {
      case "user": role = .user
      case "assistant": role = .assistant
      default: return nil
      }

      var parts: [GemmaPart] = []
      var toolCalls: [GemmaToolCall] = []

      if let text = msg["content"] as? String {
        parts.append(.text(text))
      } else if let blocks = msg["content"] as? [[String: Any]] {
        var toolResultsInUser: [GemmaMessage] = []
        for b in blocks {
          guard let bType = b["type"] as? String else { return nil }
          switch bType {
          case "text":
            if let t = b["text"] as? String { parts.append(.text(t)) }
          case "image":
            guard let src = b["source"] as? [String: Any],
                  (src["type"] as? String) == "base64",
                  let mime = src["media_type"] as? String,
                  let b64 = src["data"] as? String,
                  let decoded = Data(base64Encoded: b64) else { return nil }
            hasMedia = true
            parts.append(.image(decoded, mimeType: mime))
          case "audio":
            guard let src = b["source"] as? [String: Any],
                  (src["type"] as? String) == "base64",
                  let mime = src["media_type"] as? String,
                  let b64 = src["data"] as? String,
                  let decoded = Data(base64Encoded: b64) else { return nil }
            hasMedia = true
            parts.append(.audio(decoded, mimeType: mime))
          case "tool_use":
            guard let cid = b["id"] as? String, let name = b["name"] as? String else { return nil }
            let inputObj = b["input"] ?? [:]
            let argsData = (try? JSONSerialization.data(withJSONObject: inputObj)) ?? Data("{}".utf8)
            let argsStr = String(data: argsData, encoding: .utf8) ?? "{}"
            toolNameByCallId[cid] = name
            toolCalls.append(GemmaToolCall(id: cid, name: name, argumentsJSON: argsStr))
          case "tool_result":
            guard let cid = b["tool_use_id"] as? String else { return nil }
            let name = toolNameByCallId[cid] ?? ""
            let contentStr = (b["content"] as? String) ?? "{}"
            toolResultsInUser.append(GemmaMessage(toolResponseID: cid, name: name, responseJSON: contentStr))
          default:
            return nil
          }
        }
        if !toolResultsInUser.isEmpty {
          bodyMessages.append(contentsOf: toolResultsInUser)
          if parts.isEmpty && toolCalls.isEmpty { continue }
        }
      }

      if let openAiCalls = msg["tool_calls"] as? [[String: Any]] {
        for c in openAiCalls {
          guard let cid = c["id"] as? String,
                let fn = c["function"] as? [String: Any],
                let name = fn["name"] as? String else { return nil }
          let argsStr = (fn["arguments"] as? String) ?? "{}"
          toolNameByCallId[cid] = name
          toolCalls.append(GemmaToolCall(id: cid, name: name, argumentsJSON: argsStr))
        }
      }

      bodyMessages.append(GemmaMessage(role: role, parts: parts, toolCalls: toolCalls))
    }

    var finalMessages: [GemmaMessage] = []
    if !systemParts.isEmpty {
      finalMessages.append(GemmaMessage(role: .system, text: systemParts.joined(separator: "\n")))
    }
    finalMessages.append(contentsOf: bodyMessages)
    guard !finalMessages.isEmpty else { return nil }

    var tools: [GemmaTool] = []
    if let rawTools = json["tools"] as? [[String: Any]] {
      for t in rawTools {
        if isAnthropic {
          guard let name = t["name"] as? String, !name.isEmpty else { return nil }
          let desc = (t["description"] as? String) ?? ""
          let schema = t["input_schema"] ?? ["type": "object", "properties": [:]]
          let schemaData = (try? JSONSerialization.data(withJSONObject: schema)) ?? Data("{}".utf8)
          tools.append(GemmaTool(name: name, description: desc, parametersJSON: String(data: schemaData, encoding: .utf8) ?? "{}"))
        } else if let fn = t["function"] as? [String: Any], let name = fn["name"] as? String, !name.isEmpty {
          let desc = (fn["description"] as? String) ?? ""
          let schema = fn["parameters"] ?? ["type": "object", "properties": [:]]
          let schemaData = (try? JSONSerialization.data(withJSONObject: schema)) ?? Data("{}".utf8)
          tools.append(GemmaTool(name: name, description: desc, parametersJSON: String(data: schemaData, encoding: .utf8) ?? "{}"))
        } else {
          return nil
        }
      }
    }
    return (finalMessages, tools, hasMedia)
  }
  #endif

  private func sendControlledError(_ conn: NWConnection, status: String, code: String, message: String) {
    let payload: [String: Any] = [
      "type": "error",
      "error": [
        "type": "overloaded_error",
        "code": code,
        "message": message,
      ],
    ]
    sendJsonResponse(conn, status: status, payload: payload)
  }

  private func sendSseHeaders(on conn: NWConnection) {
    let header = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n"
    conn.send(content: Data(header.utf8), completion: .idempotent)
  }

  private func sendSseEvent(on conn: NWConnection, event: String, payload: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: payload),
          let str = String(data: data, encoding: .utf8) else { return }
    let frame = "event: \(event)\ndata: \(str)\n\n"
    conn.send(content: Data(frame.utf8), completion: .idempotent)
  }

  private func sendOpenAISseChunk(
    on conn: NWConnection,
    id: String,
    model: String,
    delta: [String: Any],
    finishReason: String?,
    usage: [String: Any]?
  ) {
    let wireReason: Any = finishReason.map { $0 as Any } ?? NSNull()
    var payload: [String: Any] = [
      "id": id,
      "object": "chat.completion.chunk",
      "model": model,
      "choices": [[
        "index": 0,
        "delta": delta,
        "finish_reason": wireReason,
      ]],
    ]
    if let usage {
      payload["usage"] = usage
    }
    guard let data = try? JSONSerialization.data(withJSONObject: payload),
          let str = String(data: data, encoding: .utf8) else { return }
    conn.send(content: Data("data: \(str)\n\n".utf8), completion: .idempotent)
  }

  private func sendRaw(on conn: NWConnection, text: String, closeAfter: Bool) {
    if closeAfter {
      conn.send(content: Data(text.utf8), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in conn.cancel() })
    } else {
      conn.send(content: Data(text.utf8), completion: .idempotent)
    }
  }

  private func sendJsonResponse(_ conn: NWConnection, status: String, payload: [String: Any]) {
    let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
    let body = String(data: data, encoding: .utf8) ?? "{}"
    sendResponse(conn, status: status, contentType: "application/json", body: body)
  }

  private func sendResponse(_ conn: NWConnection, status: String, contentType: String, body: String) {
    let data = Data(body.utf8)
    let header = "HTTP/1.1 \(status)\r\nContent-Type: \(contentType)\r\nContent-Length: \(data.count)\r\nConnection: close\r\n\r\n"
    var out = Data(header.utf8)
    out.append(data)
    conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
  }
}
