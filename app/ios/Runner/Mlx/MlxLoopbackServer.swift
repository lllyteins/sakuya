import Foundation
import Network

/// In-process 127.0.0.1 OpenAI (`/v1/chat/completions`) and Anthropic (`/anthropic/v1/messages`)
/// SSE loopback gateway backed by MlxSlotManager, with static system-prefix PromptCache tracking
/// and 3x 6-gram repetition loop cutoff.
final class MlxLoopbackServer {
  static let shared = MlxLoopbackServer()

  /// Capability flag exposed via `dsh/mlx` getStatus. Stays false until Phase Next
  /// wires real `MLXLLM`/`MLXVLM` generation behind the loopback routes so clients
  /// stay on cloud fallback instead of hitting the 503 guard below.
  static let inferenceWired = false

  private let listenerQueue = DispatchQueue(label: "app.familypocket.mlx.loopback.net")
  private let stateLock = NSLock()
  private let startLock = NSLock()
  private var listener: NWListener?
  private(set) var port: Int = 0
  let authToken: String = UUID().uuidString.replacingOccurrences(of: "-", with: "")

  /// Hash of the last static system prefix kept warm in PromptCache.
  private var cachedPrefixHash: Int = 0

  func startIfNeeded() -> (port: Int, token: String) {
    // Serialize listener creation without holding stateLock while waiting for NWListener readiness.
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
      // Run NWListener on listenerQueue while caller waits without holding listenerQueue (fixes P0-2 deadlock).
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

      // Startup timed out or failed: cancel the listener so a later retry cannot leak a stray socket.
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

  /// Returns true if the static system prompt prefix matches the cached prefix (zero dynamic timestamps/UUIDs).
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

  /// Accumulates TCP segments until `\r\n\r\n` + full `Content-Length` payload is received.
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

    let bodyStr = parts.count > 1 ? parts.dropFirst().joined(separator: "\r\n\r\n") : "{}"
    let json = (try? JSONSerialization.jsonObject(with: Data(bodyStr.utf8))) as? [String: Any] ?? [:]
    let systemPrompt = (json["system"] as? String) ?? ""
    _ = recordPrefixCacheHit(systemPrompt: systemPrompt)

    if reqLine.contains("/v1/chat/completions") || reqLine.contains("/anthropic/v1/messages") {
      guard Self.inferenceWired else {
        // Native MLXLLM/MLXVLM generation is Phase Next; fail loudly instead of
        // returning an empty 200 SSE that clients surface as a blank reply.
        sendResponse(
          conn,
          status: "503 Service Unavailable",
          contentType: "application/json",
          body: "{\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"on-device MLX inference is not wired in this build\"}}"
        )
        return
      }
      // Phase Next installs the generation handler here; keep the guard until then.
      sendResponse(
        conn,
        status: "503 Service Unavailable",
        contentType: "application/json",
        body: "{\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"on-device MLX inference handler is unavailable\"}}"
      )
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
