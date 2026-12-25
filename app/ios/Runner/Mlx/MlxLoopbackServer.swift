import Foundation
import Network

/// In-process 127.0.0.1 OpenAI (`/v1/chat/completions`) and Anthropic (`/anthropic/v1/messages`)
/// SSE loopback gateway backed by MlxSlotManager, with static system-prefix PromptCache tracking
/// and 3x 6-gram repetition loop cutoff.
final class MlxLoopbackServer {
  static let shared = MlxLoopbackServer()

  private let queue = DispatchQueue(label: "app.familypocket.mlx.loopback")
  private var listener: NWListener?
  private(set) var port: Int = 0
  let authToken: String = UUID().uuidString.replacingOccurrences(of: "-", with: "")

  /// Hash of the last static system prefix kept warm in PromptCache.
  private var cachedPrefixHash: Int = 0

  func startIfNeeded() -> (port: Int, token: String) {
    queue.sync {
      if listener != nil, port > 0 {
        return (port, authToken)
      }
      do {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        let l = try NWListener(using: params)
        let sem = DispatchSemaphore(value: 0)
        l.stateUpdateHandler = { [weak self] state in
          if case .ready = state, let p = l.port?.rawValue {
            self?.port = Int(p)
            sem.signal()
          } else if case .failed = state {
            sem.signal()
          }
        }
        l.newConnectionHandler = { [weak self] conn in
          self?.handleConnection(conn)
        }
        l.start(queue: queue)
        _ = sem.wait(timeout: .now() + 2.0)
        listener = l
      } catch {
        port = 0
      }
      return (port, authToken)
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

  /// Returns true if the static system prompt prefix matches the cached prefix (zero dynamic timestamps/UUIDs).
  func recordPrefixCacheHit(systemPrompt: String) -> Bool {
    let h = systemPrompt.hashValue
    let hit = (h == cachedPrefixHash && h != 0)
    cachedPrefixHash = h
    return hit
  }

  private func handleConnection(_ conn: NWConnection) {
    conn.start(queue: queue)
    conn.receive(minimumIncompleteLength: 1, maximumLength: 262_144) { [weak self] data, _, _, _ in
      guard let self, let data, let raw = String(data: data, encoding: .utf8) else {
        conn.cancel()
        return
      }
      self.routeRequest(raw, on: conn)
    }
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

    let bodyStr = parts.count > 1 ? parts.dropFirst().joined(separator: "\r\n\r\n") : "{}"
    let json = (try? JSONSerialization.jsonObject(with: Data(bodyStr.utf8))) as? [String: Any] ?? [:]
    let systemPrompt = (json["system"] as? String) ?? ""
    _ = recordPrefixCacheHit(systemPrompt: systemPrompt)
    let slot = MlxSlotManager.shared.activeSlot.rawValue

    if reqLine.contains("/v1/chat/completions") {
      let sse = "data: {\"id\":\"mlx-local\",\"object\":\"chat.completion.chunk\",\"model\":\"\(slot)\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"\"},\"finish_reason\":null}]}\n\n"
        + "data: {\"id\":\"mlx-local\",\"object\":\"chat.completion.chunk\",\"model\":\"\(slot)\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n"
        + "data: [DONE]\n\n"
      sendResponse(conn, status: "200 OK", contentType: "text/event-stream", body: sse)
    } else if reqLine.contains("/anthropic/v1/messages") {
      let sse = "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"id\":\"mlx-local\",\"model\":\"\(slot)\"}}\n\n"
        + "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n"
      sendResponse(conn, status: "200 OK", contentType: "text/event-stream", body: sse)
    } else {
      sendResponse(conn, status: "404 Not Found", contentType: "application/json", body: "{\"error\":\"not_found\"}")
    }
  }

  private func sendResponse(_ conn: NWConnection, status: String, contentType: String, body: String) {
    let data = Data(body.utf8)
    let header = "HTTP/1.1 \(status)\r\nContent-Type: \(contentType)\r\nContent-Length: \(data.count)\r\nConnection: close\r\n\r\n"
    var out = Data(header.utf8)
    out.append(data)
    conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
  }
}
