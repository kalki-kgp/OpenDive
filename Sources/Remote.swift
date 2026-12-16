import AppKit
import CryptoKit
import Network

/// Another Mac running OpenDive, paired with a code. The secret itself is in the Keychain.
struct RemoteMac: Codable, Equatable, Identifiable {
  var id = UUID()
  /// Its name on the local network.
  var name: String
}

/// The pairing code. At 100 random bits it can't be guessed, so it's used directly as the key for
/// the encrypted connection: without it, a connection never opens.
enum PairingCode {
  private static let letters = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
  private static let account = "this Mac"

  static func new() -> String {
    var random = SystemRandomNumberGenerator()
    let code = (0..<20).map { _ in letters.randomElement(using: &random)! }
    return stride(from: 0, to: 20, by: 4).map { String(code[$0..<$0 + 4]) }.joined(separator: "-")
  }
  static func clean(_ text: String) throws -> String {
    let code = text.uppercased().filter { $0.isLetter || $0.isNumber }
    guard code.count == 20, code.allSatisfy(letters.contains) else { throw Problem("A pairing code has 20 letters and numbers.") }
    return code
  }

  private static func query(_ account: String) -> [CFString: Any] {
    [kSecClass: kSecClassGenericPassword, kSecAttrService: "OpenDive paired Mac", kSecAttrAccount: account]
  }
  static func read(_ id: UUID?) -> String? {
    var result: CFTypeRef?
    let request = query(id?.uuidString ?? account).merging([kSecReturnData: true]) { $1 }
    guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
    return String(data: data, encoding: .utf8)
  }
  /// Saves the code for another Mac, or this Mac's own when there is no id.
  static func write(_ code: String?, for id: UUID?) throws {
    let item = query(id?.uuidString ?? account)
    SecItemDelete(item as CFDictionary)
    guard let code else { return }
    let status = SecItemAdd(item.merging([kSecValueData: Data(code.utf8)]) { $1 } as CFDictionary, nil)
    guard status == errSecSuccess else { throw Problem("The Keychain did not save the code (\(status)).") }
  }

  static func parameters(_ code: String) throws -> NWParameters {
    let secret = SymmetricKey(data: Data(try clean(code).utf8))
    let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: secret, info: Data("OpenDive remote 1".utf8), outputByteCount: 32)
    let tls = NWProtocolTLS.Options()
    let options = tls.securityProtocolOptions
    let keyData = key.withUnsafeBytes { DispatchData(bytes: $0) }
    let name = Data("opendive".utf8).withUnsafeBytes { DispatchData(bytes: $0) }
    sec_protocol_options_add_pre_shared_key(options, keyData as __DispatchData, name as __DispatchData)
    sec_protocol_options_append_tls_ciphersuite(options, tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))!)
    sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
    sec_protocol_options_set_max_tls_protocol_version(options, .TLSv12)
    let tcp = NWProtocolTCP.Options()
    (tcp.noDelay, tcp.enableKeepalive, tcp.keepaliveIdle) = (true, true, 5)
    let parameters = NWParameters(tls: tls, tcp: tcp)
    parameters.includePeerToPeer = true
    return parameters
  }
}

// MARK: Messages

enum RemoteRequest: Codable {
  case hello(name: String)
  case look(after: Double?, coordinates: Connection.Coordinates, frames: Int)
  /// The time of the picture travels along, so the other Mac can refuse if its user has acted since.
  case perform(Action, space: PictureSpace, seen: Double)
  case letGo
}
enum RemoteReply: Codable {
  case hello(name: String, uptime: Double)
  case look(frames: [Frame], thumbnails: [Data], space: PictureSpace, facts: String)
  case done(String)
  case problem(String)
}
private struct Envelope<Body: Codable>: Codable {
  var id: Int
  var body: Body
}

/// Sends and receives whole messages over one encrypted connection.
final class RemoteChannel: @unchecked Sendable {
  let connection: NWConnection
  private static let limit = 64 << 20
  init(_ connection: NWConnection) { self.connection = connection }

  func open(timeout: Double = 8) async throws {
    let once = Once()
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
        connection.stateUpdateHandler = { state in
          switch state {
          case .ready: once.run { done.resume() }
          case .failed, .cancelled, .waiting(.tls):
            once.run { done.resume(throwing: Problem("The other Mac refused the connection. Check its pairing code.")) }
          default: break
          }
        }
        connection.start(queue: .global(qos: .userInitiated))
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
          once.run {
            self.connection.cancel()
            done.resume(throwing: Problem("The other Mac did not answer. Check that OpenDive is open there, on the same network."))
          }
        }
      }
    } onCancel: { connection.cancel() }
  }
  func send(_ message: some Encodable) async throws {
    let encoder = PropertyListEncoder()
    encoder.outputFormat = .binary
    let body = try encoder.encode(message)
    var length = UInt32(body.count).bigEndian
    let data = Data(bytes: &length, count: 4) + body
    try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
      connection.send(content: data, completion: .contentProcessed { error in
        if let error { done.resume(throwing: error) } else { done.resume() }
      })
    }
  }
  func receive<T: Decodable>(_ type: T.Type) async throws -> T {
    let head = try await read(4)
    let length = head.reduce(0) { $0 << 8 | Int($1) }
    guard length > 0, length <= Self.limit else { throw Problem("The other Mac sent something unreadable.") }
    return try PropertyListDecoder().decode(type, from: try await read(length))
  }
  private func read(_ count: Int) async throws -> Data {
    try await withCheckedThrowingContinuation { done in
      connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
        if let data, data.count == count { done.resume(returning: data) } else {
          done.resume(throwing: error ?? Problem("The connection to the other Mac ended."))
        }
      }
    }
  }
}
private final class Once: @unchecked Sendable {
  private let lock = NSLock()
  private var ran = false
  func run(_ body: () -> Void) {
    let first = lock.withLock {
      defer { ran = true }
      return !ran
    }
    if first { body() }
  }
}

// MARK: The Mac being used

/// Lets a paired Mac see and use this one. Off unless the user turns it on. This Mac's own rules
/// still hold: steps wait while its user is busy, safety checks run here, and Stop ends it.
@MainActor final class RemoteHost {
  private let hands: Hands
  private let isFree: () -> Bool
  /// Tells the hands how the visitor's model wants its pictures.
  private let prepare: (Connection.Coordinates, Int) -> Void
  /// The visiting Mac's name, or nil when it leaves.
  var onVisitor: ((String?) -> Void)?
  private var listener: NWListener?
  private var channel: RemoteChannel?
  private var steps: [Int: Task<Void, Never>] = [:]
  private(set) var port: NWEndpoint.Port?

  init(hands: Hands, isFree: @escaping () -> Bool, prepare: @escaping (Connection.Coordinates, Int) -> Void) {
    (self.hands, self.isFree, self.prepare) = (hands, isFree, prepare)
  }
  static let service = "_opendive._tcp"

  func start(code: String, advertised: Bool = true) async throws {
    stop()
    let listener = try NWListener(using: try PairingCode.parameters(code))
    if advertised { listener.service = NWListener.Service(name: Self.name, type: Self.service) }
    listener.newConnectionHandler = { [weak self] connection in Task { @MainActor in await self?.welcome(connection) } }
    let once = Once()
    try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
      listener.stateUpdateHandler = { state in
        switch state {
        case .ready: once.run { done.resume() }
        case .failed(let error): once.run { done.resume(throwing: error) }
        default: break
        }
      }
      listener.start(queue: .global(qos: .userInitiated))
    }
    self.listener = listener
    port = listener.port
  }
  func stop() {
    listener?.cancel()
    listener = nil
    dismiss()
  }
  /// Ends the visit, but keeps listening.
  func dismiss() {
    for step in steps.values { step.cancel() }
    steps = [:]
    guard let channel else { return }
    self.channel = nil
    channel.connection.cancel()
    onVisitor?(nil)
    Task { await hands.letGo() }
  }
  static var name: String { Host.current().localizedName ?? "Mac" }

  private func welcome(_ connection: NWConnection) async {
    let channel = RemoteChannel(connection)
    do {
      try await channel.open()
      let first = try await channel.receive(Envelope<RemoteRequest>.self)
      guard case .hello(let name) = first.body else { return connection.cancel() }
      guard self.channel == nil, isFree() else {
        try await channel.send(Envelope(id: first.id, body: RemoteReply.problem("That Mac is busy with something else.")))
        return connection.cancel()
      }
      self.channel = channel
      try await channel.send(Envelope(id: first.id, body: RemoteReply.hello(name: Self.name, uptime: ProcessInfo.processInfo.systemUptime)))
      let visitor = String(name.prefix(60))
      Log.shared.add(.info, "\(visitor) is using this Mac")
      onVisitor?(visitor)
      while self.channel === channel {
        let request = try await channel.receive(Envelope<RemoteRequest>.self)
        take(request, channel)
      }
    } catch {
      connection.cancel()
      if self.channel === channel { dismiss() }
    }
  }
  private func take(_ request: Envelope<RemoteRequest>, _ channel: RemoteChannel) {
    if case .letGo = request.body {
      for step in steps.values { step.cancel() }
      steps = [:]
    }
    steps[request.id] = Task {
      let reply: RemoteReply
      do { reply = try await answer(request.body) } catch { reply = .problem(error.localizedDescription) }
      steps[request.id] = nil
      try? await channel.send(Envelope(id: request.id, body: reply))
    }
  }
  private func answer(_ request: RemoteRequest) async throws -> RemoteReply {
    guard isFree() else { throw Problem("That Mac is busy with something else.") }
    switch request {
    case .hello: throw Problem("Already connected.")
    case .look(let time, let coordinates, let frames):
      prepare(coordinates, max(1, min(12, frames)))
      let look = try await hands.look(after: time)
      return .look(frames: look.frames, thumbnails: look.thumbnails, space: look.space, facts: look.facts)
    case .perform(let action, let space, let seen):
      if action.touchesMac, hands.userActed(since: seen) {
        throw Problem("The person at that Mac used it after this picture was taken, so it is out of date. Look again.")
      }
      Log.shared.add(.action, "From the other Mac: \(Session.describe(action))")
      return .done(try await hands.perform(action, in: Look(space: space)))
    case .letGo:
      await hands.letGo()
      return .done("")
    }
  }
}

// MARK: The Mac doing the thinking

/// Uses another Mac as if it were this one.
@MainActor final class RemoteHands: Hands {
  private let endpoint: NWEndpoint
  private let code: String
  private let connection: () -> Connection?
  private var channel: RemoteChannel?
  private var waiting: [Int: CheckedContinuation<RemoteReply, Error>] = [:]
  private var next = 1
  /// Added to this Mac's clock to get the other's.
  private var offset = 0.0
  /// When the model's newest picture was taken, on the other Mac's clock. Zero once it has been
  /// acted on: what changes after that is the model's own doing.
  private var seen = 0.0
  var onConnected: ((String) -> Void)?

  init(endpoint: NWEndpoint, code: String, connection: @escaping () -> Connection?) {
    (self.endpoint, self.code, self.connection) = (endpoint, code, connection)
  }
  convenience init(_ mac: RemoteMac, connection: @escaping () -> Connection?) throws {
    guard let code = PairingCode.read(mac.id) else { throw Problem("Add the pairing code for \(mac.name) again in Settings.") }
    self.init(endpoint: .service(name: mac.name, type: RemoteHost.service, domain: "local.", interface: nil), code: code, connection: connection)
  }

  func look(after time: Double?) async throws -> Look {
    guard let model = connection() else { throw Problem("Add a model in Settings first.") }
    let reply = try await ask(.look(after: time.map { $0 + offset }, coordinates: model.coordinates, frames: model.frames))
    guard case .look(let frames, let thumbnails, let space, let facts) = reply else { throw Problem("The other Mac gave an unexpected answer.") }
    seen = frames.last?.time ?? 0
    return Look(frames: frames, thumbnails: thumbnails, space: space, facts: facts)
  }
  func perform(_ action: Action, in look: Look) async throws -> String {
    let taken = seen
    if action.touchesMac { seen = .greatestFiniteMagnitude }
    guard case .done(let result) = try await ask(.perform(action, space: look.space, seen: taken)) else { return "" }
    return result
  }
  /// The other Mac checks this itself, since it knows about its user first.
  func userActed(since time: Double) -> Bool { false }
  func letGo() async {
    guard channel != nil else { return }
    _ = try? await ask(.letGo)
  }
  func disconnect() {
    channel?.connection.cancel()
    channel = nil
    fail(Problem("Disconnected from the other Mac."))
  }

  func connect() async throws {
    guard channel == nil else { return }
    let channel = RemoteChannel(NWConnection(to: endpoint, using: try PairingCode.parameters(code)))
    try await channel.open()
    let sent = ProcessInfo.processInfo.systemUptime
    try await channel.send(Envelope(id: 0, body: RemoteRequest.hello(name: RemoteHost.name)))
    let reply = try await channel.receive(Envelope<RemoteReply>.self).body
    switch reply {
    case .hello(let name, let uptime):
      let now = ProcessInfo.processInfo.systemUptime
      offset = uptime - (sent + now) / 2
      self.channel = channel
      onConnected?(name)
    case .problem(let text):
      channel.connection.cancel()
      throw Problem(text)
    default: throw Problem("The other Mac gave an unexpected answer.")
    }
    Task {
      do {
        while self.channel === channel {
          let message = try await channel.receive(Envelope<RemoteReply>.self)
          waiting.removeValue(forKey: message.id)?.resume(returning: message.body)
        }
      } catch {
        guard self.channel === channel else { return }
        self.channel = nil
        fail(Problem("The connection to the other Mac ended."))
      }
    }
  }
  private func fail(_ problem: Problem) {
    let all = waiting.values
    waiting = [:]
    for one in all { one.resume(throwing: problem) }
  }
  private func ask(_ request: RemoteRequest) async throws -> RemoteReply {
    try await connect()
    guard let channel else { throw Problem("The connection to the other Mac ended.") }
    let id = next
    next += 1
    let reply: RemoteReply = try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { answer in
        waiting[id] = answer
        Task {
          do { try await channel.send(Envelope(id: id, body: request)) } catch {
            waiting.removeValue(forKey: id)?.resume(throwing: error)
          }
        }
      }
    } onCancel: {
      Task { @MainActor in self.waiting.removeValue(forKey: id)?.resume(throwing: CancellationError()) }
    }
    if case .problem(let text) = reply { throw Problem(text) }
    return reply
  }
}

/// Sends the session's steps to this Mac or to another, whichever is chosen.
@MainActor final class HandsSwitch: Hands {
  var current: Hands
  init(_ hands: Hands) { current = hands }
  func look(after time: Double?) async throws -> Look { try await current.look(after: time) }
  func perform(_ action: Action, in look: Look) async throws -> String { try await current.perform(action, in: look) }
  func userActed(since time: Double) -> Bool { current.userActed(since: time) }
  func letGo() async { await current.letGo() }
}

/// Macs on this network that allow OpenDive to use them.
@MainActor final class RemoteFinder: ObservableObject {
  @Published private(set) var names: [String] = []
  @Published private(set) var isSearching = false
  private var browser: NWBrowser?
  func start() {
    guard browser == nil else { return }
    let browser = NWBrowser(for: .bonjour(type: RemoteHost.service, domain: nil), using: NWParameters())
    browser.browseResultsChangedHandler = { results, _ in
      let found = results.compactMap { if case .service(let name, _, _, _) = $0.endpoint { name } else { nil } }.sorted()
      Task { @MainActor in self.names = found }
    }
    browser.start(queue: .main)
    self.browser = browser
    isSearching = true
  }
  func stop() {
    browser?.cancel()
    browser = nil
    isSearching = false
  }
}
