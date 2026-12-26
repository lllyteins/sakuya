import Foundation
import Network

/// In-process 127.0.0.1 OpenAI (`/v1/chat/completions`) and Anthropic (`/anthropic/v1/messages`)
/// streaming & non-streaming loopback gateway backed by `MlxSlotManager`, with static
/// system-prefix PromptCache tracking and 3x 6-gram repetition loop cutoff.
final class MlxLoopbackServer {
  static let shared = MlxLoopbackServer()

  /// Capability flag exposed via `dsh/mlx` getStatus. True whenever this binary links
  /// `MLX` + `MLXLLM` + `MLXLMCommon`.
  static var inferenceWired: Bool { MlxSlotManager.inferenceSupported }

  private let listenerQueue = DispatchQueue(label: "app.familypocket.mlx.loopback.net")
  private let stateLock = NSLock()
  private let startLock = NSLock()
  private var listener: NWListener?
  private(set) var port: Int = 0
  let authToken: String = UUID().uuidString.replacingOccurrences(of: "-", with: "")

  /// Hash of the last static system prefix kept warm in PromptCache.
  private var cachedPrefixHash: Int = 0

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

  /// Returns true if the static system prompt prefix matches the cached prefix.
  func recordPrefixCacheHit(systemPrompt: String) -> Bool {
    stateLock.lock()
    defer { stateLock.unlock() }
    let h = systemPrompt.hashValue
    let hit = (h == cachedPrefixHash && h != 0)
    cachedPrefixHash = h
    return hit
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
      if let sep = acc.range(of: Data("\r\n\r\n".utf8)) {
        let headerStr = String(data: acc[..<sep.lowerBound], encoding: .utf8) ?? ""
        let expectedLen = Self.parseContentLength(headerStr)
        let bodyBytes = acc.count - sep.upperBound
        if bodyBytes >= expectedLen || isComplete {
          if let raw = String(data: acc, encoding: .utf8) {
            self.routeRequest(raw, on: conn)
          } else {
            conn.cancel()
          }
          return
        }
      }
      if isComplete || error != nil || acc.count > 4 * 1024 * 1024 {
        if let raw = String(data: acc, encoding: .utf8), !raw.isEmpty {
          self.routeRequest(raw, on: conn)
        } else {
          conn.cancel()
        }
        return
      }
      self.receiveFullRequest(conn, buffer: acc)
    }
  }

  private static func parseContentLength(_ headers: String) -> Int {
    for line in headers.components(separatedBy: "\r\n") {
      let lower = line.lowercased()
      if lower.hasPrefix("content-length:") {
        return Int(lower.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) ?? 0
      }
    }
    return 0
  }

  private func routeRequest(_ raw: String, on conn: NWConnection) {
    let parts = raw.components(separatedBy: "\r\n\r\n")
    let headerLines = (parts.first ?? "").components(separatedBy: "\r\n")
    let reqLine = headerLines.first ?? ""
    let authorized = headerLines.contains { line in
      let lower = line.lowercased()
      return (lower.hasPrefix("authorization: bearer ") && line.hasSuffix(authToken))
        || (lower.hasPrefix("x-api-key: ") && line.hasSuffix(authToken))
    }
    guard authorized else {
      sendResponse(conn, status: "401 Unauthorized", contentType: "application/json", body: "{\"error\":\"unauthorized\"}")
      return
    }

    let isOpenAI = reqLine.contains("/v1/chat/completions")
    let isAnthropic = reqLine.contains("/anthropic/v1/messages")
    guard isOpenAI || isAnthropic else {
      sendResponse(conn, status: "404 Not Found", contentType: "application/json", body: "{\"error\":\"not_found\"}")
      return
    }

    guard Self.inferenceWired else {
      sendResponse(
        conn,
        status: "503 Service Unavailable",
        contentType: "application/json",
        body: "{\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"on-device MLX inference is not wired in this build\"}}"
      )
      return
    }

    guard MlxSlotManager.shared.isGpuExecutionAllowed else {
      sendResponse(
        conn,
        status: "503 Service Unavailable",
        contentType: "application/json",
        body: "{\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"on-device GPU is paused in background\"}}"
      )
      return
    }

    guard MlxSlotManager.shared.hasLoadedModel else {
      sendResponse(
        conn,
        status: "503 Service Unavailable",
        contentType: "application/json",
        body: "{\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"no on-device MLX model is loaded\"}}"
      )
      return
    }

    let bodyStr = parts.count > 1 ? parts.dropFirst().joined(separator: "\r\n\r\n") : "{}"
    let json = (try? JSONSerialization.jsonObject(with: Data(bodyStr.utf8))) as? [String: Any] ?? [:]

    let modelName = (json["model"] as? String) ?? MlxSlotManager.shared.activeSlot.rawValue
    let streamRequested = (json["stream"] as? Bool) ?? false
    let temperature = (json["temperature"] as? Double) ?? 0.7
    let defaultMaxTokens = isOpenAI ? 600 : 300
    let maxTokens = (json["max_tokens"] as? Int) ?? defaultMaxTokens

    let systemPrompt = Self.extractSystemPrompt(from: json)
    _ = recordPrefixCacheHit(systemPrompt: systemPrompt)
    let normalizedMessages = Self.normalizeMessages(from: json, systemPrompt: systemPrompt, isAnthropic: isAnthropic)
    let normalizedTools = Self.normalizeTools(from: json, isAnthropic: isAnthropic)

    let messageId = "msg_\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16))"

    let genTask = Task.detached(priority: .userInitiated) { [weak self] in
      guard let self else { conn.cancel(); return }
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
      }

      do {
        let result = try await MlxSlotManager.shared.generateChat(
          messages: normalizedMessages,
          tools: normalizedTools,
          maxTokens: maxTokens,
          temperature: temperature
        ) { piece in
          guard streamRequested else { return }
          if isAnthropic {
            self.sendSseEvent(on: conn, event: "content_block_delta", payload: [
              "type": "content_block_delta",
              "index": 0,
              "delta": ["type": "text_delta", "text": piece],
            ])
          } else {
            self.sendOpenAISseChunk(on: conn, id: messageId, model: modelName, delta: ["content": piece], finishReason: nil)
          }
        }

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
            let stopReason = result.toolCalls.isEmpty ? "end_turn" : "tool_use"
            self.sendSseEvent(on: conn, event: "message_delta", payload: [
              "type": "message_delta",
              "delta": ["stop_reason": stopReason, "stop_sequence": NSNull()],
              "usage": ["output_tokens": 0],
            ])
            self.sendSseEvent(on: conn, event: "message_stop", payload: ["type": "message_stop"])
            conn.send(content: Data(), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in conn.cancel() })
          } else {
            self.sendOpenAISseChunk(on: conn, id: messageId, model: modelName, delta: [:], finishReason: result.finishReason)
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
            let payload: [String: Any] = [
              "id": messageId,
              "type": "message",
              "role": "assistant",
              "model": modelName,
              "content": contentBlocks,
              "stop_reason": result.toolCalls.isEmpty ? "end_turn" : "tool_use",
              "usage": ["input_tokens": 0, "output_tokens": 0],
            ]
            self.sendJsonResponse(conn, status: "200 OK", payload: payload)
          } else {
            let payload: [String: Any] = [
              "id": messageId,
              "object": "chat.completion",
              "model": modelName,
              "choices": [[
                "index": 0,
                "message": ["role": "assistant", "content": result.text],
                "finish_reason": result.finishReason,
              ]],
            ]
            self.sendJsonResponse(conn, status: "200 OK", payload: payload)
          }
        }
      } catch {
        if streamRequested {
          if isAnthropic {
            self.sendSseEvent(on: conn, event: "error", payload: [
              "type": "error",
              "error": ["type": "api_error", "message": error.localizedDescription],
            ])
          }
          conn.cancel()
        } else {
          self.sendJsonResponse(conn, status: "503 Service Unavailable", payload: [
            "type": "error",
            "error": ["type": "overloaded_error", "message": error.localizedDescription],
          ])
        }
      }
    }

    MlxSlotManager.shared.registerInFlightTask(genTask)
    conn.stateUpdateHandler = { state in
      switch state {
      case .cancelled, .failed:
        genTask.cancel()
      default:
        break
      }
    }
  }

  private static func extractSystemPrompt(from json: [String: Any]) -> String {
    if let s = json["system"] as? String { return s }
    if let arr = json["system"] as? [[String: Any]] {
      return arr.compactMap { $0["text"] as? String }.joined(separator: "\n")
    }
    return ""
  }

  private static func normalizeMessages(
    from json: [String: Any],
    systemPrompt: String,
    isAnthropic: Bool
  ) -> [[String: any Sendable]] {
    var out: [[String: any Sendable]] = []
    if !systemPrompt.isEmpty {
      out.append(["role": "system", "content": systemPrompt])
    }
    let rawMessages = (json["messages"] as? [[String: Any]]) ?? []
    for msg in rawMessages {
      let role = (msg["role"] as? String) ?? "user"
      if let text = msg["content"] as? String {
        out.append(["role": role, "content": text])
      } else if let blocks = msg["content"] as? [[String: Any]] {
        var textParts: [String] = []
        for b in blocks {
          let bType = (b["type"] as? String) ?? ""
          if bType == "text", let t = b["text"] as? String {
            textParts.append(t)
          } else if bType == "tool_result" {
            let contentStr: String
            if let s = b["content"] as? String {
              contentStr = s
            } else if let sub = b["content"] as? [[String: Any]] {
              contentStr = sub.compactMap { $0["text"] as? String }.joined(separator: "\n")
            } else {
              contentStr = ""
            }
            out.append(["role": "tool", "content": contentStr])
          } else if bType == "tool_use", let name = b["name"] as? String {
            let inputData = (try? JSONSerialization.data(withJSONObject: b["input"] ?? [:])) ?? Data("{}".utf8)
            let inputStr = String(data: inputData, encoding: .utf8) ?? "{}"
            textParts.append("[tool_call:\(name) \(inputStr)]")
          }
        }
        if !textParts.isEmpty {
          out.append(["role": role, "content": textParts.joined(separator: "\n")])
        }
      }
    }
    if out.isEmpty {
      out.append(["role": "user", "content": ""])
    }
    _ = isAnthropic
    return out
  }

  private static func normalizeTools(
    from json: [String: Any],
    isAnthropic: Bool
  ) -> [[String: any Sendable]]? {
    guard let rawTools = json["tools"] as? [[String: Any]], !rawTools.isEmpty else {
      return nil
    }
    var specs: [[String: any Sendable]] = []
    for t in rawTools {
      if isAnthropic {
        guard let name = t["name"] as? String, !name.isEmpty else { continue }
        let desc = (t["description"] as? String) ?? ""
        let params = toSendableMap((t["input_schema"] as? [String: Any]) ?? ["type": "object", "properties": [:]])
        specs.append([
          "type": "function",
          "function": [
            "name": name,
            "description": desc,
            "parameters": params,
          ] as [String: any Sendable],
        ])
      } else {
        specs.append(toSendableMap(t))
      }
    }
    return specs.isEmpty ? nil : specs
  }

  private static func toSendableValue(_ value: Any) -> any Sendable {
    if let s = value as? String { return s }
    if let b = value as? Bool { return b }
    if let i = value as? Int { return i }
    if let d = value as? Double { return d }
    if let arr = value as? [Any] { return arr.map { toSendableValue($0) } }
    if let dict = value as? [String: Any] { return toSendableMap(dict) }
    return String(describing: value)
  }

  private static func toSendableMap(_ dict: [String: Any]) -> [String: any Sendable] {
    var out: [String: any Sendable] = [:]
    for (k, v) in dict {
      out[k] = toSendableValue(v)
    }
    return out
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
    finishReason: String?
  ) {
    let wireReason: Any = finishReason.map { $0 as Any } ?? NSNull()
    let payload: [String: Any] = [
      "id": id,
      "object": "chat.completion.chunk",
      "model": model,
      "choices": [[
        "index": 0,
        "delta": delta,
        "finish_reason": wireReason,
      ]],
    ]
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
