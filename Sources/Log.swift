import Foundation

/// What OpenDive did and why, for the log window and for `~/Library/Logs/OpenDive/session.log`.
/// Keys and pictures never go in. The file can be read while the app runs.
final class Log: @unchecked Sendable {
  enum Kind: String, CaseIterable, Codable {
    case user, model, thinking, action, result, request, voice, safety, problem, info
  }
  struct Entry: Identifiable, Equatable {
    private static let clock: DateFormatter = {
      let clock = DateFormatter()
      clock.locale = Locale(identifier: "en_US_POSIX")
      clock.dateFormat = "HH:mm:ss.SSS"
      return clock
    }()
    var id: Int
    var time: Date
    var kind: Kind
    /// The request this belongs to, so one exchange can be copied on its own.
    var request: Int
    var text: String
    var line: String {
      "\(Self.clock.string(from: time))  #\(request)  \(kind.rawValue.padding(toLength: 8, withPad: " ", startingAt: 0))  \(text.replacingOccurrences(of: "\n", with: "\n    "))"
    }
  }
  #if TESTING
    static let shared = Log(file: nil)
  #else
    static let shared = Log(file: defaultFile)
  #endif
  static let defaultFile = URL.libraryDirectory.appending(path: "Logs/OpenDive/session.log")

  private let lock = NSLock()
  private var entries: [Entry] = []
  private var next = 1
  private var request = 0
  private var handle: FileHandle?
  let file: URL?
  private var watchers: [UUID: AsyncStream<Void>.Continuation] = [:]
  private let limit = 3_000

  init(file: URL?) {
    self.file = file
    guard let file else { return }
    let files = FileManager.default
    try? files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    let path = file.path(percentEncoded: false)
    // Keep the previous session's log, then start a new one.
    let old = file.deletingPathExtension().appendingPathExtension("previous.log")
    if files.fileExists(atPath: path) {
      try? files.removeItem(at: old)
      try? files.moveItem(at: file, to: old)
    }
    files.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o600])
    handle = try? FileHandle(forWritingTo: file)
  }

  @discardableResult
  func startRequest() -> Int {
    lock.withLock {
      request += 1
      return request
    }
  }
  func add(_ kind: Kind, _ text: String) {
    let outs = lock.withLock {
      let entry = Entry(id: next, time: .now, kind: kind, request: request, text: String(text.prefix(40_000)))
      next += 1
      entries.append(entry)
      if entries.count > limit { entries.removeFirst(entries.count - limit) }
      try? handle?.write(contentsOf: Data((entry.line + "\n").utf8))
      return Array(watchers.values)
    }
    for out in outs { out.yield() }
  }
  func all(_ kinds: Set<Kind> = Set(Kind.allCases)) -> [Entry] {
    lock.withLock { entries.filter { kinds.contains($0.kind) } }
  }
  func lastRequest() -> String {
    lock.withLock { entries.filter { $0.request == request }.map(\.line).joined(separator: "\n") }
  }
  func everything() -> String { lock.withLock { entries.map(\.line).joined(separator: "\n") } }
  /// Clears the window. The file keeps its lines.
  func clear() {
    let outs = lock.withLock {
      entries = []
      return Array(watchers.values)
    }
    for out in outs { out.yield() }
  }
  func changes() -> AsyncStream<Void> {
    AsyncStream(bufferingPolicy: .bufferingNewest(1)) { out in
      let id = UUID()
      lock.withLock { watchers[id] = out }
      out.onTermination = { [weak self] _ in self?.lock.withLock { self?.watchers[id] = nil } }
    }
  }
}
