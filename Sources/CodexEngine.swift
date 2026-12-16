import Foundation

/// Uses the Codex command line and the ChatGPT plan it is signed in with. Codex gets no shell and
/// cannot write files: it only looks at the pictures and answers.
struct CodexEngine: Engine {
  let connection: Connection

  static var executable: String? {
    let home = URL.homeDirectory.path(percentEncoded: false)
    return [
      "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
      "/opt/homebrew/bin/codex", "/usr/local/bin/codex", home + ".local/bin/codex",
    ].first { FileManager.default.isExecutableFile(atPath: $0) }
  }

  static func prompt(_ request: EngineRequest) -> String {
    var parts = [request.system]
    for turn in request.turns { parts.append((turn.role == .user ? "USER:\n" : "YOU ANSWERED:\n") + turn.plain) }
    return parts.joined(separator: "\n\n")
  }

  func reply(to request: EngineRequest) -> AsyncThrowingStream<EngineEvent, Error> {
    AsyncThrowingStream { out in
      let work = Task {
        do {
          let text = try await ask(request)
          out.yield(.text(text))
          out.finish()
        } catch { out.finish(throwing: error) }
      }
      out.onTermination = { _ in work.cancel() }
    }
  }

  private func ask(_ request: EngineRequest) async throws -> String {
    guard let program = Self.executable else { throw Problem("Install Codex, then sign in with ChatGPT.") }
    let files = FileManager.default
    let folder = files.temporaryDirectory.appending(path: "opendive-codex-" + UUID().uuidString)
    try files.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? files.removeItem(at: folder) }
    let question = folder.appending(path: "question.txt")
    let answer = folder.appending(path: "answer.txt")
    try Data(Self.prompt(request).utf8).write(to: question)

    let process = Process()
    process.executableURL = URL(filePath: program)
    process.currentDirectoryURL = folder
    process.environment = Shell.plainEnvironment
    var arguments = [
      "exec", "--ignore-user-config", "--ephemeral", "--skip-git-repo-check", "--sandbox", "read-only", "--disable",
      "shell_tool", "--color", "never", "--output-last-message", answer.path(percentEncoded: false),
    ]
    if !connection.model.isEmpty { arguments += ["--model", connection.model] }
    let pictures = (request.turns.last?.pictures ?? []).suffix(max(1, connection.frames))
    for (i, picture) in pictures.enumerated() {
      let file = folder.appending(path: "frame\(i).jpg")
      try picture.write(to: file)
      arguments += ["--image", file.path(percentEncoded: false)]
    }
    process.arguments = arguments + ["-"]
    let input = try FileHandle(forReadingFrom: question)
    defer { try? input.close() }
    process.standardInput = input
    process.standardOutput = FileHandle.nullDevice
    let log = folder.appending(path: "log.txt")
    files.createFile(atPath: log.path(percentEncoded: false), contents: nil)
    let errors = try FileHandle(forWritingTo: log)
    defer { try? errors.close() }
    process.standardError = errors

    let deadline = ContinuousClock.now + .seconds(connection.replyTimeout)
    try process.run()
    do {
      while process.isRunning {
        guard ContinuousClock.now < deadline else { throw Problem("Codex took too long to answer.") }
        try await Task.sleep(for: .milliseconds(60))
      }
    } catch {
      process.terminate()
      throw error
    }
    guard process.terminationStatus == 0, let text = try? String(contentsOf: answer, encoding: .utf8), !text.isEmpty
    else { throw Problem(Self.reason((try? String(contentsOf: log, encoding: .utf8)) ?? "")) }
    return text
  }
  /// Codex explains itself in its log, for example when the plan's usage has run out.
  static func reason(_ log: String) -> String {
    guard let line = log.split(separator: "\n").last(where: { $0.hasPrefix("ERROR:") }) else {
      return "Codex did not answer. Run “codex login status” to check the sign-in."
    }
    return "Codex: " + line.dropFirst(6).trimmingCharacters(in: .whitespaces).prefix(300)
  }
}

extension Connection {
  /// Starts whatever the connection needs and returns something that can answer.
  func engine() async throws -> any Engine {
    switch kind {
    case .api: try ChatEngine(self)
    case .local: try await LocalServer.shared.engine(for: self)
    case .codex: CodexEngine(connection: self)
    }
  }
}
