import Foundation

/// One message in the conversation with the model.
struct Turn: Equatable {
  enum Role: String { case user, assistant }
  var role: Role
  var text: String
  /// JPEG pictures, oldest first.
  var pictures: [Data] = []
}

struct EngineRequest {
  var system: String
  var turns: [Turn]
}

struct TokenUse: Equatable {
  var input = 0
  var cached = 0
  var output = 0
}

enum EngineEvent: Equatable {
  /// The model is thinking. The text itself is only for the log.
  case thinking(String)
  case text(String)
  case usage(TokenUse)
  /// The server was busy and the request is being sent again.
  case retry(Int, String)
}

protocol Engine: Sendable {
  func reply(to request: EngineRequest) -> AsyncThrowingStream<EngineEvent, Error>
}

/// Talks to any server with an OpenAI-style `/chat/completions`, reading the reply as it is written.
struct ChatEngine: Engine {
  let connection: Connection
  var base: URL
  var model: String
  var key: String?
  var session: URLSession = .opendive
  /// Pauses before each retry, in seconds.
  var retries: [Double] = [0.4, 1.2, 3]

  init(_ connection: Connection, session: URLSession = .opendive) throws {
    guard let url = URL(string: connection.url), let host = url.host(), url.scheme == "https" || Self.isLocal(host)
    else { throw Problem("\(connection.name) needs an https address. Plain http only works on this Mac.") }
    self.init(connection: connection, base: url, model: connection.model, key: try connection.readKey(), session: session)
  }
  init(connection: Connection, base: URL, model: String, key: String?, session: URLSession = .opendive) {
    self.connection = connection
    self.base = base
    self.model = model
    self.key = key
    self.session = session
  }
  static func isLocal(_ host: String) -> Bool { ["localhost", "127.0.0.1", "::1"].contains(host) }

  func body(_ request: EngineRequest) -> [String: Any] {
    var messages: [[String: Any]] = [["role": "system", "content": request.system]]
    for turn in request.turns {
      if turn.pictures.isEmpty {
        messages.append(["role": turn.role.rawValue, "content": turn.text])
        continue
      }
      var content: [[String: Any]] = turn.pictures.map {
        ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64," + $0.base64EncodedString()]]
      }
      content.append(["type": "text", "text": turn.text])
      messages.append(["role": turn.role.rawValue, "content": content])
    }
    var body: [String: Any] = [
      "model": model, "messages": messages, "stream": true, "stream_options": ["include_usage": true],
      "max_tokens": connection.maxReplyTokens, "temperature": connection.temperature,
    ]
    let thinks = connection.thinking != .off
    switch connection.thinkingSwitch {
    case .template:
      // Servers disagree on the name, and ignore the one they don't know.
      body["chat_template_kwargs"] = ["enable_thinking": thinks, "thinking": thinks]
      if thinks { body["reasoning_effort"] = connection.thinking.rawValue }
    case .effort: body["reasoning_effort"] = thinks ? connection.thinking.rawValue : "none"
    case .none: break
    }
    // Thinking is written before the reply and counts against the same limit.
    if thinks { body["max_tokens"] = connection.maxReplyTokens + 8_000 }
    return body
  }

  func reply(to request: EngineRequest) -> AsyncThrowingStream<EngineEvent, Error> {
    AsyncThrowingStream { out in
      let work = Task {
        do {
          let data = try JSONSerialization.data(withJSONObject: body(request))
          var attempt = 0
          while true {
            do {
              try await send(data) { out.yield($0) }
              break
            } catch let busy as Busy {
              guard attempt < retries.count else { throw Problem(busy.text) }
              out.yield(.retry(attempt + 1, busy.text))
              try await Task.sleep(for: .seconds(retries[attempt]))
              attempt += 1
            }
          }
          out.finish()
        } catch { out.finish(throwing: Self.plain(error, connection.name)) }
      }
      out.onTermination = { _ in work.cancel() }
    }
  }

  private struct Busy: Error { let text: String }

  private func send(_ data: Data, _ emit: (EngineEvent) -> Void) async throws {
    var request = URLRequest(url: base.appending(path: "chat/completions"), timeoutInterval: connection.replyTimeout)
    request.httpMethod = "POST"
    request.httpBody = data
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
    if let key { request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization") }
    let (bytes, response) = try await session.bytes(for: request)
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    guard status == 200 else {
      var text = ""
      for try await line in bytes.lines {
        text += line
        if text.count > 2_000 { break }
      }
      let detail = Self.message(text)
      if [429, 500, 502, 503, 504, 529].contains(status) {
        throw Busy(text: "\(connection.name) is busy right now (\(status)). \(detail)")
      }
      throw Problem(Self.explain(status, connection.name, detail))
    }
    var wrote = false
    for try await line in bytes.lines {
      guard line.hasPrefix("data:") else { continue }
      let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
      if payload == "[DONE]" { break }
      guard let event = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any] else { continue }
      if let error = event["error"] as? [String: Any] {
        let text = error["message"] as? String ?? "The server stopped the reply."
        if wrote { throw Problem(text) }
        throw Busy(text: text)
      }
      if let use = event["usage"] as? [String: Any] {
        let details = use["prompt_tokens_details"] as? [String: Any]
        emit(
          .usage(
            TokenUse(
              input: use["prompt_tokens"] as? Int ?? 0, cached: details?["cached_tokens"] as? Int ?? 0,
              output: use["completion_tokens"] as? Int ?? 0)))
      }
      for choice in event["choices"] as? [[String: Any]] ?? [] {
        guard let delta = choice["delta"] as? [String: Any] else { continue }
        if let thought = (delta["reasoning_content"] ?? delta["reasoning"]) as? String, !thought.isEmpty {
          emit(.thinking(thought))
        }
        if let text = delta["content"] as? String, !text.isEmpty {
          wrote = true
          emit(.text(text))
        }
      }
    }
    try Task.checkCancellation()
  }

  static func message(_ body: String) -> String {
    guard let json = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any] else {
      return String(body.prefix(200))
    }
    let error = json["error"] as? [String: Any]
    return String(((error?["message"] ?? json["message"] ?? json["detail"]) as? String ?? "").prefix(300))
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }
  static func explain(_ status: Int, _ name: String, _ detail: String) -> String {
    switch status {
    case 401, 403: "\(name) refused the key. Check it in Settings, under Models."
    case 402: "\(name) says the account has no credit left."
    case 404: "\(name) has no such model or address. \(detail)"
    case 413: "That was too much to send to \(name) at once. Lower the frames or picture size."
    case 507: "This Mac doesn't have enough free memory for \(name). Close some apps and try again."
    default: "\(name) returned an error (\(status)). \(detail)"
    }
  }
  static func plain(_ error: Error, _ name: String) -> Error {
    guard let network = error as? URLError else { return error }
    switch network.code {
    case .cancelled: return CancellationError()
    case .timedOut: return Problem("\(name) took too long to answer.")
    case .notConnectedToInternet, .networkConnectionLost: return Problem("The internet connection dropped.")
    case .cannotConnectToHost, .cannotFindHost: return Problem("\(name) can't be reached.")
    default: return Problem("\(name): \(network.localizedDescription)")
    }
  }

  /// The context window the server reports for the model, when it does.
  func reportedContext() async -> Int? {
    var request = URLRequest(url: base.appending(path: "models"), timeoutInterval: 8)
    if let key { request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization") }
    guard let (data, _) = try? await session.data(for: request),
      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let entry = (json["data"] as? [[String: Any]])?.first(where: { $0["id"] as? String == model })
    else { return nil }
    return entry["max_model_len"] as? Int ?? entry["context_length"] as? Int
  }
}

extension URLSession {
  /// No cookies, no cache, and never follow a redirect with the key attached.
  static let opendive: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.httpShouldSetCookies = false
    config.urlCache = nil
    config.waitsForConnectivity = false
    return URLSession(configuration: config, delegate: StayPut(), delegateQueue: nil)
  }()
  private final class StayPut: NSObject, URLSessionTaskDelegate {
    func urlSession(
      _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
      newRequest request: URLRequest
    ) async -> URLRequest? { nil }
  }
}
