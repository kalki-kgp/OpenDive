import Foundation

/// Runs a model folder through oMLX, reachable only from this Mac and only with a one-time key.
/// Loading takes a while, so the server stays up until the user unloads it or quits.
actor LocalServer {
  enum State: Equatable {
    case off
    case starting
    case ready
    case failed(String)
  }
  static let shared = LocalServer()
  static let program = "/Applications/oMLX.app/Contents/MacOS/omlx-cli"
  static let modelsFolder = URL.homeDirectory.appending(path: "Models")
  static let draftsFolder = URL.homeDirectory.appending(path: "models-drafts")

  private var process: Process?
  private var folder: URL?
  private var base: URL?
  private var key = ""
  private var starting: Task<ChatEngine, Error>?
  private(set) var state = State.off
  private var watchers: [UUID: AsyncStream<State>.Continuation] = [:]

  /// Model folders that can read pictures, so they can be used to see the screen.
  static func models(in root: URL = modelsFolder) -> [URL] {
    let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
    return folders.filter { folder in
      guard let data = try? Data(contentsOf: folder.appending(path: "config.json")),
        let config = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
      else { return false }
      return config["vision_config"] != nil
    }.sorted { $0.lastPathComponent < $1.lastPathComponent }
  }
  /// A draft model made for this one, matched by the start of its name (family, size, variant).
  static func draft(for model: URL, in root: URL = draftsFolder) -> URL? {
    let prefix = model.lastPathComponent.split(separator: "-").prefix(3).joined(separator: "-").lowercased()
    let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
    return folders.first {
      $0.lastPathComponent.lowercased().hasPrefix(prefix)
        && FileManager.default.fileExists(atPath: $0.appending(path: "config.json").path(percentEncoded: false))
    }
  }

  func states() -> AsyncStream<State> {
    AsyncStream { out in
      let id = UUID()
      watchers[id] = out
      out.yield(state)
      out.onTermination = { _ in Task { await self.forget(id) } }
    }
  }
  private func forget(_ id: UUID) { watchers[id] = nil }
  private func set(_ new: State) {
    state = new
    for out in watchers.values { out.yield(new) }
  }

  /// Returns an engine for the model, starting or switching the server if it has to.
  func engine(for connection: Connection) async throws -> ChatEngine {
    let wanted = URL(filePath: connection.model, directoryHint: .isDirectory)
    if let base, process?.isRunning == true, folder == wanted {
      return ChatEngine(connection: connection, base: base, model: wanted.lastPathComponent, key: key, session: .opendive)
    }
    if let starting, folder == wanted { return try await starting.value }
    stop()
    folder = wanted
    set(.starting)
    let task = Task { try await launch(connection, wanted) }
    starting = task
    do {
      let engine = try await task.value
      starting = nil
      set(.ready)
      return engine
    } catch {
      if folder == wanted {
        stop()
        set(.failed(error.localizedDescription))
      }
      throw error
    }
  }

  func stop() {
    starting?.cancel()
    starting = nil
    if let process, process.isRunning { process.terminate() }
    process = nil
    base = nil
    folder = nil
    key = ""
    set(.off)
  }

  private func launch(_ connection: Connection, _ model: URL) async throws -> ChatEngine {
    let files = FileManager.default
    guard files.isExecutableFile(atPath: Self.program) else {
      throw Problem("Install oMLX to run models on this Mac.")
    }
    guard files.fileExists(atPath: model.appending(path: "config.json").path(percentEncoded: false)) else {
      throw Problem("There is no model at \(model.path(percentEncoded: false)).")
    }
    let home = files.temporaryDirectory.appending(path: "opendive-" + UUID().uuidString)
    try files.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    let port = Int.random(in: 49_152...65_000)
    let key = UUID().uuidString + UUID().uuidString
    let name = model.lastPathComponent
    func save(_ object: [String: Any], _ file: String) throws {
      try JSONSerialization.data(withJSONObject: object).write(to: home.appending(path: file))
    }
    try save(
      ["auth": ["api_key": key, "skip_api_key_verification": false, "allow_unauthenticated_inference": false]],
      "settings.json")
    var options: [String: Any] = ["qwen4_ple_ssd_offload": true, "mtp_enabled": connection.draft.isEmpty]
    if !connection.draft.isEmpty {
      options["dflash_enabled"] = true
      options["dflash_draft_model"] = connection.draft
    }
    try save(["version": 3, "models": [name: options]], "model_settings.json")

    let process = Process()
    process.executableURL = URL(filePath: Self.program)
    process.arguments = [
      "serve", "--host", "127.0.0.1", "--port", String(port), "--headless", "--base-path",
      home.path(percentEncoded: false), "--model-dir", model.deletingLastPathComponent().path(percentEncoded: false),
      "--memory-guard", "aggressive", "--max-concurrent-requests", "1", "--log-level", "warning",
      // Keeps what was read from the instructions and earlier steps. Deleted with the folder on quit.
      "--paged-ssd-cache-dir", home.appending(path: "cache").path(percentEncoded: false), "--paged-ssd-cache-max-size", "6GB",
      "--hot-cache-max-size", "2GB",
    ]
    process.environment = Shell.plainEnvironment
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    process.terminationHandler = { ended in
      try? FileManager.default.removeItem(at: home)
      Task { await self.ended(ended) }
    }
    do { try process.run() } catch {
      try? files.removeItem(at: home)
      throw error
    }
    self.process = process
    self.key = key
    let base = URL(string: "http://127.0.0.1:\(port)/v1")!
    let engine = ChatEngine(connection: connection, base: base, model: name, key: key)
    for _ in 0..<200 {
      try await Task.sleep(for: .milliseconds(150))
      guard process.isRunning else { throw Problem("The local model server stopped while starting. Check free memory.") }
      if await engine.reportedContext() != nil {
        self.base = base
        return engine
      }
    }
    throw Problem("The local model server did not start.")
  }
  private func ended(_ old: Process) {
    guard process === old else { return }
    process = nil
    base = nil
    if state == .ready { set(.failed("The local model server stopped.")) }
  }
}
