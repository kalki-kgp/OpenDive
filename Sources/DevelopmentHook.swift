#if DEVELOPMENT
  import AppKit

  /// Reads commands from a file, so the running app can be tested from a shell. Only in builds made
  /// with `DEV=1 ./build.sh`: in a normal build, no other program can tell OpenDive what to do.
  @MainActor enum DevelopmentHook {
    static let file = URL.applicationSupportDirectory.appending(path: "OpenDive/development.txt")

    static func start(_ app: AppModel) {
      Log.shared.add(.info, "Development build. Screen \(!Runner.Missing.now.screen), control \(!Runner.Missing.now.control)")
      Task {
        while true {
          try? await Task.sleep(for: .milliseconds(150))
          guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
          try? FileManager.default.removeItem(at: file)
          for line in text.split(separator: "\n") { run(String(line), app) }
        }
      }
    }
    private static func run(_ line: String, _ app: AppModel) {
      let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
      let rest = parts.count > 1 ? parts[1] : ""
      Log.shared.add(.info, "Test: \(line)")
      switch parts[0] {
      case "ask":
        if !app.isShown { app.show(voice: false) }
        app.submit(rest)
      case "draft": app.draft = rest
      case "show": app.show(voice: false)
      case "hide": app.hide()
      case "stop": app.stop()
      case "voice": app.toggleVoice()
      case "new": app.session.newConversation()
      case "settings": app.windows.showSettings(app, page: SettingsPage(rawValue: rest))
      case "log": app.windows.showLog(app)
      case "hear":
        app.voice.testSound = rest.isEmpty ? nil : URL(filePath: rest)
        if app.voice.isOn { app.toggleVoice() }
        if !rest.isEmpty { app.toggleVoice() }
      case "practice":
        app.windows.showPractice(app)
        if let area = NSScreen.screens.first?.visibleFrame { app.windows.practice?.setFrameTopLeftPoint(CGPoint(x: area.midX - 260, y: area.maxY - 70)) }
      case "seen":
        // Saves the picture the model would get now, to check what is left out of it.
        Task {
          do {
            let look = try await app.runner.look(after: nil)
            try look.frames.last?.jpeg.write(to: URL(filePath: rest))
            Log.shared.add(.info, "Seen:\n" + look.facts)
          } catch { Log.shared.add(.problem, error.localizedDescription) }
        }
      case "notes": app.windows.showNotes(app)
      case "welcome": app.windows.showWelcome(app)
      case "close": NSApp.windows.filter { $0.styleMask.contains(.closable) }.forEach { $0.close() }
      case "display": app.runner.choose(DisplayInfo.all().first { $0.number == Int(rest) })
      case "model":
        if let found = app.preferences.connections.first(where: { $0.name.localizedCaseInsensitiveContains(rest) }) { app.select(found.id) }
      case "style":
        if let i = app.preferences.connections.firstIndex(where: { $0.id == app.preferences.connection?.id }), let style = Connection.Style(rawValue: rest) {
          app.preferences.connections[i].style = style
        }
      case "set":
        // set KEY JSON, such as: set pointerStyle "bloom"
        let pair = rest.split(separator: " ", maxSplits: 1).map(String.init)
        guard pair.count == 2, let data = try? JSONEncoder().encode(app.preferences),
          var all = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let value = try? JSONSerialization.jsonObject(with: Data(pair[1].utf8), options: .fragmentsAllowed)
        else { return }
        all[pair[0]] = value
        if let new = try? JSONSerialization.data(withJSONObject: all), let read = try? JSONDecoder().decode(Preferences.self, from: new) {
          app.preferences = read
        }
      default: Log.shared.add(.problem, "Unknown test command \(parts[0])")
      }
    }
  }
#endif
