import AppKit

/// Finds an app by the name a person would say: "Search", "my browser Search", "vs code".
enum AppFinder {
  struct Found: Equatable {
    var name: String
    var url: URL
  }
  /// Safari lives in a sealed part of the system, outside the usual folders.
  static let folders = [
    "/Applications", "/Applications/Utilities", URL.homeDirectory.appending(path: "Applications").path(percentEncoded: false),
    "/System/Applications", "/System/Applications/Utilities", "/System/Cryptexes/App/System/Applications",
    "/System/Library/CoreServices",
  ]

  static func installed(_ folders: [String] = folders) -> [Found] {
    var seen = Set<String>()
    var found: [Found] = []
    for folder in folders {
      for file in ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).sorted()
      where file.hasSuffix(".app") && seen.insert(file).inserted {
        found.append(Found(name: String(file.dropLast(4)), url: URL(filePath: folder).appending(path: file)))
      }
    }
    return found
  }

  /// The one app meant, or a problem that names the close ones so the model can choose.
  static func match(_ spoken: String, in apps: [Found]) throws -> Found {
    let wanted = simple(spoken)
    guard !wanted.isEmpty else { throw Problem("Which app?") }
    if let exact = apps.first(where: { $0.name.lowercased() == spoken.lowercased() }) { return exact }
    if let same = apps.first(where: { simple($0.name) == wanted }) { return same }
    let nicknames = ["vscode": "visualstudiocode", "chrome": "googlechrome", "settings": "systemsettings",
      "systempreferences": "systemsettings", "word": "microsoftword", "excel": "microsoftexcel"]
    if let full = nicknames[wanted], let app = apps.first(where: { simple($0.name) == full }) { return app }
    let starts = apps.filter { simple($0.name).hasPrefix(wanted) }
    if starts.count == 1 { return starts[0] }
    let close = starts.isEmpty ? apps.filter { simple($0.name).contains(wanted) } : starts
    if close.count == 1 { return close[0] }
    throw Problem(
      close.isEmpty
        ? "No app called “\(spoken)” is installed."
        : "Several apps match “\(spoken)”: \(close.prefix(6).map(\.name).joined(separator: ", ")). Use the full name.")
  }
  /// Lower case letters and digits only, without words people add around a name.
  static func simple(_ name: String) -> String {
    let extra: Set<String> = ["the", "my", "app", "application", "browser", "please"]
    let words = name.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    let kept = words.filter { !extra.contains($0) }
    return (kept.isEmpty ? words : kept).joined()
  }

  /// An app named by these words alone. Many apps are called by an ordinary word, which a model takes as just that.
  static func named(_ words: String, in apps: [Found] = installed()) -> Found? {
    let wanted = words.trimmingCharacters(in: CharacterSet(charactersIn: " .!,\n")).lowercased()
    return apps.first { $0.name.lowercased() == wanted }
  }

  /// Opens the app, or brings it forward, and waits until it is in front.
  @MainActor static func open(_ spoken: String) async throws -> String {
    var apps = installed()
    for running in NSWorkspace.shared.runningApplications where running.activationPolicy == .regular {
      if let name = running.localizedName, let url = running.bundleURL, !apps.contains(where: { $0.url == url }) {
        apps.append(Found(name: name, url: url))
      }
    }
    let app = try match(spoken, in: apps)
    let options = NSWorkspace.OpenConfiguration()
    options.activates = true
    let opened = try await NSWorkspace.shared.openApplication(at: app.url, configuration: options)
    for _ in 0..<40 {
      if NSWorkspace.shared.frontmostApplication?.processIdentifier == opened.processIdentifier {
        return "\(app.name) is in front."
      }
      opened.activate()
      try await Task.sleep(for: .milliseconds(50))
    }
    return "\(app.name) is open but not in front yet. Check the next picture."
  }
}
