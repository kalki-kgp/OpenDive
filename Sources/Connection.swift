import Foundation
import Security

/// Where a model lives and how to talk to it. Keys are never part of this: only where to find them.
struct Connection: Codable, Equatable, Identifiable {
  enum Kind: String, Codable, CaseIterable {
    /// Any server with an OpenAI-style `/chat/completions`.
    case api
    /// A model folder on this Mac, served privately by oMLX while OpenDive runs.
    case local
    /// The Codex command line, signed in with ChatGPT.
    case codex
  }
  enum KeySource: Codable, Equatable {
    case none
    /// Saved from Settings into this app's own Keychain item.
    case saved
    /// An existing Keychain item, by its service name.
    case keychain(String)
    case environment(String)
    /// A shell command that prints a key, for keys that expire.
    case command(String)
  }
  /// How the model writes positions. Asking a model for the wrong one puts every click off target.
  enum Coordinates: String, Codable, CaseIterable { case thousand, pixels }
  enum Thinking: String, Codable, CaseIterable { case off, low, medium, high }
  /// How a server is told how much to think. There is no standard for it.
  enum ThinkingSwitch: String, Codable, CaseIterable { case template, effort, none }
  /// How the model says what to do: tool calls, which models are trained for, or one command per
  /// line of text, for servers and programs without them.
  enum Style: String, Codable, CaseIterable { case tools, lines }

  /// Codex is a program, not a server, and only writes text.
  var callsTools: Bool { kind != .codex && style == .tools }

  var id = UUID()
  var name: String
  var kind = Kind.api
  var url = ""
  var model = ""
  var key = KeySource.none
  var coordinates = Coordinates.thousand
  var thinking = Thinking.off
  var thinkingSwitch = ThinkingSwitch.template
  var style = Style.tools
  /// Recent frames sent with each request. More frames show movement and cost more.
  var frames = 3
  var contextWindow = 128_000
  var maxReplyTokens = 1_200
  var temperature = 0.0
  var replyTimeout = 45.0
  /// Local only: a smaller model that speeds up the main one.
  var draft = ""
  /// Cost per million tokens, for the usage display. Zero when unknown or free.
  var inputPrice = 0.0
  var cachedPrice = 0.0
  var outputPrice = 0.0

  /// Reads the key each time, so a changed key works without a restart. Never log the result.
  func readKey() throws -> String? {
    switch key {
    case .none: return nil
    case .saved:
      guard let value = SavedKey.read(id) else { throw Problem("Add a key for \(name) in Settings, under Models.") }
      return value
    case .keychain(let service):
      let value = try? Shell.run("/usr/bin/security", ["find-generic-password", "-s", service, "-w"])
      guard let value, !value.isEmpty else { throw Problem("No Keychain item is called “\(service)”.") }
      return value
    case .environment(let name):
      guard let value = ProcessInfo.processInfo.environment[name], !value.isEmpty else {
        throw Problem("The environment variable \(name) is not set.")
      }
      return value
    case .command(let command):
      guard let value = try? Shell.run("/bin/zsh", ["-lc", command]), !value.isEmpty else {
        throw Problem("The key command for \(name) printed nothing.")
      }
      return value
    }
  }

  /// SubQ's Savant always thinks, and refuses any temperature but 1. Asked for positions from 0 to
  /// 1000 it missed most targets. In pixels it hit all of them.
  static var savant: Connection {
    Connection(
      name: "SubQ Savant", url: "https://api.subq.ai/v1", model: "subq-savant-latest", key: .command("subq-key"),
      coordinates: .pixels, thinking: .low, thinkingSwitch: .effort, contextWindow: 4_000_000, maxReplyTokens: 4_000,
      temperature: 1, inputPrice: 0.1, cachedPrice: 0.01, outputPrice: 0.5)
  }

  /// Connections this Mac is already set up for, offered on first launch.
  static func detected() -> [Connection] {
    var found: [Connection] = []
    if (try? Shell.run("/usr/bin/security", ["find-generic-password", "-s", "nebius-api-key"])) != nil {
      found.append(
        Connection(
          name: "DeepSeek Flash", url: "https://api.tokenfactory.eu-south1.nebius.com/v1",
          model: "deepseek-ai/DeepSeek-V4.1-Flash-1017-fast", key: .keychain("nebius-api-key"),
          contextWindow: 1_048_576, inputPrice: 0.6, cachedPrice: 0.012, outputPrice: 2.4))
      found.append(
        Connection(
          name: "GLM 5.4", url: "https://api.tokenfactory.eu-south1.nebius.com/v1", model: "zai-org/GLM-5.4",
          key: .keychain("nebius-api-key"), coordinates: .pixels,
          // With thinking off it writes its thoughts into the reply and never gets to the call.
          style: .lines, contextWindow: 1_048_576, inputPrice: 1.4,
          cachedPrice: 0.26, outputPrice: 4.4))
    }
    if (try? Shell.run("/bin/zsh", ["-lc", "command -v subq-key"])) != nil { found.append(savant) }
    found += LocalServer.models().map { folder in
      Connection(
        name: String(folder.lastPathComponent.split(separator: "-").prefix(2).joined(separator: " ")), kind: .local,
        model: folder.path(percentEncoded: false), frames: 2, contextWindow: 262_144, maxReplyTokens: 600,
        draft: LocalServer.draft(for: folder)?.path(percentEncoded: false) ?? "")
    }
    if CodexEngine.executable != nil {
      found.append(Connection(name: "Codex", kind: .codex, frames: 1, contextWindow: 272_000, replyTimeout: 90))
    }
    return found
  }
}

/// Keys typed into Settings, in the Keychain under this app's name.
enum SavedKey {
  private static func query(_ id: UUID) -> [CFString: Any] {
    [kSecClass: kSecClassGenericPassword, kSecAttrService: "OpenDive model key", kSecAttrAccount: id.uuidString]
  }
  static func read(_ id: UUID) -> String? {
    var result: CFTypeRef?
    let found = SecItemCopyMatching(query(id).merging([kSecReturnData: true]) { $1 } as CFDictionary, &result)
    guard found == errSecSuccess, let data = result as? Data else { return nil }
    return String(data: data, encoding: .utf8)
  }
  static func write(_ key: String, for id: UUID) throws {
    delete(id)
    let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !trimmed.lowercased().hasPrefix("bearer ") else {
      throw Problem("Paste the key by itself, without “Bearer”.")
    }
    let status = SecItemAdd(query(id).merging([kSecValueData: Data(trimmed.utf8)]) { $1 } as CFDictionary, nil)
    guard status == errSecSuccess else { throw Problem("The Keychain did not save the key (\(status)).") }
  }
  static func delete(_ id: UUID) { SecItemDelete(query(id) as CFDictionary) }
}

enum Shell {
  /// Runs a program and returns what it printed. Throws when it fails.
  static func run(_ path: String, _ arguments: [String]) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    let output = Pipe()
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    process.standardInput = FileHandle.nullDevice
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
      throw Problem("\(URL(fileURLWithPath: path).lastPathComponent) failed (\(process.terminationStatus)).")
    }
    return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
  }
  /// The few variables child programs need. Everything else, keys included, stays out.
  static var plainEnvironment: [String: String] {
    ProcessInfo.processInfo.environment.filter {
      ["HOME", "TMPDIR", "USER", "PATH", "LANG", "LC_ALL"].contains($0.key)
    }
  }
}
