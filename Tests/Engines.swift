import Foundation

/// Answers requests inside the test process. Nothing reaches the network.
final class FakeServer: URLProtocol, @unchecked Sendable {
  nonisolated(unsafe) static var replies: [(Int, String)] = []
  nonisolated(unsafe) static var requests: [URLRequest] = []
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() {}
  override func startLoading() {
    Self.requests.append(request)
    let (status, body) = Self.replies.isEmpty ? (500, "") : Self.replies.removeFirst()
    let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(body.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }
  static func session(_ replies: [(Int, String)]) -> URLSession {
    Self.replies = replies
    requests = []
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [FakeServer.self]
    return URLSession(configuration: config)
  }
}

func testEngines() async throws {
  expectEqual(
    CodexEngine.reason("user\nhi\nERROR: You’ve hit your usage limit.\n"), "Codex: You’ve hit your usage limit.", "Codex's own words")
  let connection = Connection(name: "Test", url: "https://example.test/v1", model: "m")
  func engine(_ replies: [(Int, String)]) throws -> ChatEngine {
    var engine = try ChatEngine(connection, session: FakeServer.session(replies))
    engine.retries = [0, 0]
    return engine
  }
  func collect(_ engine: ChatEngine) async throws -> [EngineEvent] {
    var events: [EngineEvent] = []
    for try await event in engine.reply(to: EngineRequest(system: "s", turns: [Turn(role: .user, text: "hi")])) {
      events.append(event)
    }
    return events
  }
  let good = """
    data: {"choices":[{"delta":{"reasoning_content":"hm"}}]}

    data: {"choices":[{"delta":{"content":"click "}}]}

    data: {"choices":[{"delta":{"content":"1,2\\n"}}]}

    data: {"choices":[],"usage":{"prompt_tokens":10,"completion_tokens":3,"prompt_tokens_details":{"cached_tokens":4}}}

    data: [DONE]

    """
  let want: [EngineEvent] = [
    .thinking("hm"), .text("click "), .text("1,2\n"), .usage(TokenUse(input: 10, cached: 4, output: 3)),
  ]
  expectEqual(try await collect(engine([(200, good)])), want, "streamed reply")

  let busy = #"{"error":{"message":"worker overloaded\n"}}"#
  let retried = try await collect(engine([(529, busy), (200, good)]))
  expectEqual(Array(retried.dropFirst()), want, "a busy server is tried again")
  expectEqual(FakeServer.requests.count, 2, "once")

  func problem(_ replies: [(Int, String)]) async -> String {
    do {
      _ = try await collect(engine(replies))
      return ""
    } catch { return error.localizedDescription }
  }
  expect(await problem([(529, busy), (529, busy), (529, busy)]).contains("busy"), "gives up after the last retry")
  expect(await problem([(401, "{}")]).contains("refused the key"), "bad key")
  expectEqual(FakeServer.requests.count, 1, "a bad key is not retried")
  let broken = "data: {\"choices\":[{\"delta\":{\"content\":\"click 1,2\\n\"}}]}\n\ndata: {\"error\":{\"message\":\"cut off\"}}\n\n"
  expectEqual(await problem([(200, broken), (200, good)]), "cut off", "a half-written reply is never replayed")

  // What is sent
  let picture = Turn(role: .user, text: "look", pictures: [Data([1, 2, 3])])
  let body = try engine([]).body(EngineRequest(system: "s", turns: [picture]))
  let messages = body["messages"] as? [[String: Any]]
  expectEqual(messages?.count, 2, "system then user")
  expectEqual((messages?[1]["content"] as? [[String: Any]])?.count, 2, "picture then text")
  expectEqual((body["chat_template_kwargs"] as? [String: Bool])?["enable_thinking"], false, "thinking is off")
  let savant = ChatEngine(connection: .savant, base: URL(string: "https://example.com")!, model: "m", key: nil).body(EngineRequest(system: "s", turns: [picture]))
  expectEqual(savant["temperature"] as? Double, 1, "Savant refuses any other temperature")
  expectEqual(savant["reasoning_effort"] as? String, "low", "Savant can't stop thinking, so it thinks little")
  expect(savant["chat_template_kwargs"] == nil, "only one way of setting thinking is sent")

  // Addresses
  expectProblem("plain http to another machine") {
    _ = try ChatEngine(Connection(name: "x", url: "http://example.test/v1", model: "m"))
  }
  _ = try ChatEngine(Connection(name: "x", url: "http://localhost:1234/v1", model: "m"))

  // Saved settings hold where the key is, never the key
  var keyed = connection
  keyed.key = .keychain("some-item")
  expectEqual(try JSONDecoder().decode(Connection.self, from: JSONEncoder().encode(keyed)), keyed, "connection round trip")

  // Finding local models
  let root = FileManager.default.temporaryDirectory.appending(path: "opendive-" + UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: root) }
  for (name, config) in [("See-35B-A3B-q2", #"{"vision_config":{}}"#), ("Text-7B", "{}")] {
    let folder = root.appending(path: "models/" + name)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data(config.utf8).write(to: folder.appending(path: "config.json"))
  }
  let draft = root.appending(path: "drafts/See-35B-A3B-draft")
  try FileManager.default.createDirectory(at: draft, withIntermediateDirectories: true)
  try Data("{}".utf8).write(to: draft.appending(path: "config.json"))
  let models = LocalServer.models(in: root.appending(path: "models"))
  expectEqual(models.map(\.lastPathComponent), ["See-35B-A3B-q2"], "only models that can see")
  expectEqual(
    LocalServer.draft(for: models[0], in: root.appending(path: "drafts"))?.lastPathComponent, "See-35B-A3B-draft", "draft")
}
