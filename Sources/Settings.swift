import AVFoundation
import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum SettingsPage: String, CaseIterable, Identifiable {
  case general, models, voice, screen, control, safety, memory, recording, macs, appearance, advanced
  static let key = "settings page"
  var id: Self { self }
  var title: String {
    switch self {
    case .control: "Mouse & Keyboard"
    case .memory: "Tasks & Memory"
    case .macs: "Other Macs"
    default: rawValue.capitalized
    }
  }
  var icon: String {
    switch self {
    case .general: "gearshape"
    case .models: "cpu"
    case .voice: "waveform"
    case .screen: "display"
    case .control: "cursorarrow.click"
    case .safety: "checkmark.shield"
    case .memory: "tray.full"
    case .recording: "record.circle"
    case .macs: "macbook.and.iphone"
    case .appearance: "paintbrush"
    case .advanced: "wrench.and.screwdriver"
    }
  }
}

struct SettingsView: View {
  @ObservedObject var app: AppModel
  @AppStorage(SettingsPage.key) private var page = SettingsPage.general

  var body: some View {
    NavigationSplitView {
      List(SettingsPage.allCases, selection: Binding { page } set: { if let new = $0 { page = new } }) {
        Label($0.title, systemImage: $0.icon)
      }.navigationSplitViewColumnWidth(190)
    } detail: {
      Form {
        switch page {
        case .general: general
        case .models: ModelSettings(app: app)
        case .voice: VoicePage(app: app)
        case .screen: screen
        case .control: control
        case .safety: safety
        case .memory: MemoryPage(app: app)
        case .recording: recording
        case .macs: MacsPage(app: app, finder: app.finder)
        case .appearance: appearance
        case .advanced: AdvancedPage(app: app)
        }
      }
      .formStyle(.grouped).navigationTitle(page.title)
      // Every page starts at its top.
      .id(page)
    }
  }

  // MARK: Pages

  @ViewBuilder private var general: some View {
    Section {
      LabeledContent("Show or hide OpenDive") { ShortcutField(combo: $app.preferences.showShortcut, standard: .show) }
      LabeledContent("Stop") { ShortcutField(combo: $app.preferences.stopShortcut, standard: .stop) }
    } footer: { Text("Pressing Escape twice also stops OpenDive.") }
    Section {
      Toggle("Open at login", isOn: Binding { app.opensAtLogin } set: { app.opensAtLogin = $0 })
      Toggle("Show in the Dock", isOn: $app.preferences.showsInDock)
      Toggle("Start listening when OpenDive is shown", isOn: $app.preferences.voice.startsWithVoice)
      Toggle("Keep working while hidden", isOn: $app.preferences.keepsWorkingWhenHidden)
      Toggle("Give the keyboard back after sending a request", isOn: $app.preferences.keepsFocusInApp)
    }
    Section("Instructions for every request") {
      TextEditor(text: $app.preferences.instructions).frame(minHeight: 90).font(.body)
    }
    Section { FolderField(title: "Save new files in", path: $app.preferences.saveFolder) }
    PermissionSection(app: app)
  }

  @ViewBuilder private var screen: some View {
    Section {
      Picker("Picture width", selection: $app.preferences.video.width) {
        ForEach([960, 1280, 1600, 1920, 2560], id: \.self) { Text("\($0) pixels").tag($0) }
      }
      Slider(value: $app.preferences.video.quality, in: 0.3...0.95) { Text("Quality") }
      Number("Captures per second", $app.preferences.video.captureRate, 1...60)
      Number("Frames kept for the model per second", $app.preferences.video.modelRate, 0.5...10)
    } footer: { Text("Larger pictures make small text easier to read, and cost more on paid models.") }
    Section {
      Toggle("Leave out private browser windows", isOn: $app.preferences.video.hidesPrivateWindows)
      Toggle("Include the pointer", isOn: $app.preferences.video.showsPointer)
      Toggle("Include the names and positions of buttons", isOn: $app.preferences.video.listsControls)
      Toggle("Include small pictures of other displays", isOn: $app.preferences.video.showsOtherDisplays)
      Toggle("Let the model see OpenDive itself", isOn: $app.preferences.video.showsOpenDive)
    }
    Section {
      Toggle("Let the model follow speech the Mac plays", isOn: $app.preferences.video.hearsMac)
      if app.preferences.video.hearsMac { Number("Seconds to include", $app.preferences.video.heardSeconds, 10...300) }
    } footer: { Text("Videos and calls become text on this Mac. The text goes to the model along with the picture.") }
    Section {
      ForEach(Array(app.preferences.hiddenApps).sorted(), id: \.self) { id in
        HStack {
          Text(NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)?.deletingPathExtension().lastPathComponent ?? id)
          Spacer()
          Button("Remove") { app.preferences.hiddenApps.remove(id) }
        }
      }
      Button("Add an App…") {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(filePath: "/Applications")
        panel.allowedContentTypes = [.applicationBundle]
        if panel.runModal() == .OK, let url = panel.url, let id = Bundle(url: url)?.bundleIdentifier { app.preferences.hiddenApps.insert(id) }
      }
    } header: { Text("Private apps") } footer: { Text("Windows of these apps never appear in the pictures the model gets.") }
    Section("Display to work on") {
      ForEach(DisplayInfo.all()) { display in
        HStack {
          Image(systemName: app.runner.display?.id == display.id ? "largecircle.fill.circle" : "circle")
          Text("\(display.number). \(display.name)")
          Spacer()
          Text("\(Int(display.bounds.width)) × \(Int(display.bounds.height))").foregroundStyle(.secondary)
        }
        .contentShape(Rectangle()).onTapGesture { app.runner.choose(display) }
      }
      Button("Use the display with the pointer") { app.runner.choose(nil) }
    }
  }

  @ViewBuilder private var control: some View {
    Section {
      Picker("Pointer speed", selection: $app.preferences.desktop.pace) {
        ForEach(PointerPace.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
      }
      Number("Delay between typed letters (ms)", $app.preferences.desktop.textMilliseconds, 0...200)
      Number("How long keys are held (ms)", $app.preferences.desktop.pressMilliseconds, 5...200)
      Toggle("Keep the pointer out of the menu bar", isOn: $app.preferences.desktop.keepBelowMenuBar)
      Toggle("Put the pointer back after a job", isOn: $app.preferences.returnsPointer)
      Toggle("Show each step on screen", isOn: $app.preferences.showsSteps)
    }
    Section {
      Number("After you move the mouse (ms)", $app.preferences.quiet.pointer, 0...5000)
      Number("After you type (ms)", $app.preferences.quiet.keyboard, 0...5000)
      Number("After you click (ms)", $app.preferences.quiet.click, 0...5000)
    } header: { Text("Wait for you") } footer: { Text("OpenDive waits this long after you use the Mac before it carries on.") }
    Section("Drawing") {
      ForEach([("drawing", "Shapes and labels"), ("ink", "Pens and writing"), ("canvas", "Canvas windows")], id: \.0) { tool, title in
        Toggle(title, isOn: allowed(tool))
      }
      Toggle("Smooth pen lines", isOn: $app.preferences.drawing.smooths)
      Slider(value: $app.preferences.drawing.speed, in: 0.25...4) { Text("Drawing speed") }
      DisclosureGroup("Pens") {
        ForEach(InkTool.allCases, id: \.self) { Toggle($0.rawValue.capitalized, isOn: allowed($0.rawValue)) }
      }
    }
  }

  @ViewBuilder private var safety: some View {
    Section {
      Picker("Before risky steps", selection: $app.preferences.safety) {
        Text("Never check").tag(SafetyMode.off)
        Text("Ask me").tag(SafetyMode.ask)
        Text("Let a model check first").tag(SafetyMode.review)
      }.pickerStyle(.inline)
      if app.preferences.safety == .review {
        Picker("Model that checks", selection: $app.preferences.reviewer) {
          Text("Same as the main model").tag(UUID?.none)
          ForEach(app.preferences.connections) { Text($0.name).tag(UUID?.some($0.id)) }
        }
      }
    } footer: {
      Text("Risky steps are those that may delete, send, buy, publish or install something, type into a password field, or run a command that changes files.")
    }
    Section { Toggle("Look again before saying a job is finished", isOn: $app.preferences.checksResult) }
  }

  @ViewBuilder private var recording: some View {
    Section {
      Toggle("Record the screen while OpenDive works", isOn: $app.preferences.recording.saves)
      Group {
        Toggle("Include the microphone", isOn: $app.preferences.recording.includesMicrophone)
        Toggle("Include the Mac’s sound", isOn: $app.preferences.recording.includesSound)
        FolderField(title: "Save in", path: $app.preferences.recording.folder)
        Number("Start a new file every (minutes)", $app.preferences.recording.splitMinutes, 0...120)
        Number("Keep recording after a job (seconds)", $app.preferences.recording.trailingSeconds, 0...60)
      }.disabled(!app.preferences.recording.saves)
    } footer: { Text("Recordings stay on this Mac. Zero minutes keeps each job in one file.") }
  }

  @ViewBuilder private var appearance: some View {
    Section {
      Picker("Pointer while working", selection: $app.preferences.pointerStyle) {
        Text("macOS pointer").tag(PointerStyle.system)
        Text("macOS pointer with click rings").tag(PointerStyle.rings)
        Text("Black arrow").tag(PointerStyle.black)
        Text("Arrow with a flower").tag(PointerStyle.bloom)
      }
      Picker("Voice flower", selection: $app.preferences.bloom) {
        ForEach(BloomResponse.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
      }
      Toggle("Animate", isOn: $app.preferences.motion)
    }
    Section("Composer") {
      Picker("Position", selection: $app.preferences.dock) { ForEach(Dock.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) } }
      Number("Distance from the top", $app.preferences.topOffset, 0...800)
    }
  }

  private func allowed(_ tool: String) -> Binding<Bool> {
    Binding { !app.preferences.disabledTools.contains(tool) } set: {
      if $0 { app.preferences.disabledTools.remove(tool) } else { app.preferences.disabledTools.insert(tool) }
    }
  }
}

// MARK: Parts

struct Number: View {
  let title: String
  @Binding var value: Double
  let range: ClosedRange<Double>
  init(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>) { (self.title, _value, self.range) = (title, value, range) }
  var body: some View {
    TextField(title, value: Binding { value } set: { value = min(range.upperBound, max(range.lowerBound, $0)) }, format: .number)
      .multilineTextAlignment(.trailing)
  }
}
extension Binding where Value == Int {
  /// Lets whole numbers use the same field.
  @MainActor var asDouble: Binding<Double> { Binding<Double> { Double(wrappedValue) } set: { wrappedValue = Int($0) } }
}

struct FolderField: View {
  let title: String
  @Binding var path: String
  var body: some View {
    LabeledContent(title) {
      HStack {
        Text(path).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
        Button("Choose…") {
          let panel = NSOpenPanel()
          (panel.canChooseDirectories, panel.canChooseFiles, panel.canCreateDirectories) = (true, false, true)
          if panel.runModal() == .OK, let url = panel.url {
            path = NSString(string: url.path(percentEncoded: false)).abbreviatingWithTildeInPath
          }
        }
      }
    }
  }
}

struct PermissionSection: View {
  @ObservedObject var app: AppModel
  var body: some View {
    Section("Permissions") {
      row("Screen Recording", "So the model can see the screen.", !app.missing.screen) {
        if !CGRequestScreenCaptureAccess() { Self.open("Privacy_ScreenCapture") }
      }
      row("Accessibility", "So OpenDive can use the pointer and keyboard.", !app.missing.control) {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if !AXIsProcessTrustedWithOptions(options) { Self.open("Privacy_Accessibility") }
      }
      row("Microphone", "Only for talking to OpenDive.", AVCaptureDevice.authorizationStatus(for: .audio) == .authorized) {
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
          Task { _ = await AVCaptureDevice.requestAccess(for: .audio); app.checkPermissions() }
        } else {
          Self.open("Privacy_Microphone")
        }
      }
    }
    .task {
      while !Task.isCancelled {
        app.checkPermissions()
        try? await Task.sleep(for: .seconds(1))
      }
    }
  }
  static func open(_ page: String) {
    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?\(page)")!)
  }
  private func row(_ title: String, _ why: String, _ granted: Bool, _ ask: @escaping () -> Void) -> some View {
    LabeledContent {
      if granted { Label("Allowed", systemImage: "checkmark.circle.fill").foregroundStyle(.green) } else { Button("Allow…", action: ask) }
    } label: {
      Text(title)
      Text(why)
    }
  }
}

private struct ModelSettings: View {
  @ObservedObject var app: AppModel
  @State private var editing: UUID?
  var body: some View {
    Section {
      ForEach(app.preferences.connections) { connection in
        HStack {
          Button { app.select(connection.id) } label: {
            Image(systemName: app.preferences.connection?.id == connection.id ? "largecircle.fill.circle" : "circle")
          }.buttonStyle(.plain).accessibilityLabel("Use \(connection.name)")
          VStack(alignment: .leading) {
            Text(connection.name)
            Text(detail(connection)).font(.caption).foregroundStyle(.secondary)
          }
          Spacer()
          if connection.kind == .local, app.preferences.connection?.id == connection.id {
            switch app.serverState {
            case .ready: Button("Unload") { app.unloadModel() }
            case .starting: ProgressView().controlSize(.small)
            default: Button("Load") { app.loadModel() }
            }
          }
          Button("Edit") { editing = editing == connection.id ? nil : connection.id }
        }
        if editing == connection.id, let i = app.preferences.connections.firstIndex(where: { $0.id == connection.id }) {
          ConnectionEditor(connection: $app.preferences.connections[i]) {
            editing = nil
            SavedKey.delete(connection.id)
            app.preferences.connections.removeAll { $0.id == connection.id }
          }
        }
      }
      HStack {
        Menu("Add") {
          Button("API") { add(Connection(name: "New model", key: .saved)) }
          Button("Model on This Mac") { add(Connection(name: "Local model", kind: .local)) }
          Button("Codex") { add(Connection(name: "Codex", kind: .codex, frames: 1, contextWindow: 272_000, replyTimeout: 90)) }
        }.fixedSize()
        Button("Find Models on This Mac") {
          let have = Set(app.preferences.connections.map { $0.kind.rawValue + $0.model })
          app.preferences.connections += Connection.detected().filter { !have.contains($0.kind.rawValue + $0.model) }
        }
      }
    }
    Section { Toggle("Load the local model when OpenDive opens", isOn: $app.preferences.loadsModelAtLaunch) }
  }
  private func add(_ connection: Connection) {
    app.preferences.connections.append(connection)
    editing = connection.id
  }
  private func detail(_ connection: Connection) -> String {
    switch connection.kind {
    case .api: "\(connection.model.isEmpty ? "No model" : connection.model), \(URL(string: connection.url)?.host() ?? "no address")"
    case .local: "On this Mac, " + (connection.model as NSString).lastPathComponent
    case .codex: "Codex command line" + (connection.model.isEmpty ? "" : ", \(connection.model)")
    }
  }
}

private struct ConnectionEditor: View {
  @Binding var connection: Connection
  let remove: () -> Void
  @State private var key = ""
  @State private var result = ""
  @State private var isTesting = false
  private enum KeyPlace: String, CaseIterable { case none = "None", saved = "Typed here", keychain = "Keychain item", environment = "Environment variable", command = "Command" }

  var body: some View {
    TextField("Name", text: $connection.name)
    switch connection.kind {
    case .api:
      TextField("Address", text: $connection.url, prompt: Text("https://api.example.com/v1"))
      TextField("Model", text: $connection.model)
      Picker("Key", selection: place) { ForEach(KeyPlace.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
      switch connection.key {
      case .none: EmptyView()
      case .saved:
        HStack {
          SecureField("API key", text: $key, prompt: Text(SavedKey.read(connection.id) == nil ? "Paste the key" : "Saved in the Keychain"))
          Button("Save") {
            do {
              try SavedKey.write(key, for: connection.id)
              result = "Key saved."
            } catch { result = error.localizedDescription }
            key = ""
          }.disabled(key.isEmpty)
        }
      case .keychain, .environment, .command: TextField("Where", text: source)
      }
    case .local:
      Picker("Model", selection: $connection.model) {
        if connection.model.isEmpty { Text("Choose").tag("") }
        ForEach(LocalServer.models(), id: \.self) { Text($0.lastPathComponent).tag($0.path(percentEncoded: false)) }
      }
      TextField("Draft model folder", text: $connection.draft, prompt: Text("Optional, makes replies faster"))
    case .codex: TextField("Model", text: $connection.model, prompt: Text("Codex’s own choice"))
    }
    Picker("Thinking", selection: $connection.thinking) { ForEach(Connection.Thinking.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) } }
    Picker("Positions", selection: $connection.coordinates) {
      Text("0 to 1000").tag(Connection.Coordinates.thousand)
      Text("Pixels").tag(Connection.Coordinates.pixels)
    }
    DisclosureGroup("More") {
      if connection.kind != .codex {
        Picker("Actions", selection: $connection.style) {
          Text("Tool calls").tag(Connection.Style.tools)
          Text("Text commands").tag(Connection.Style.lines)
        }.help("Tool calls suit almost every model. Choose text commands for a server without them.")
      }
      Picker("How thinking is set", selection: $connection.thinkingSwitch) {
        Text("Chat template").tag(Connection.ThinkingSwitch.template)
        Text("reasoning_effort").tag(Connection.ThinkingSwitch.effort)
        Text("Not sent").tag(Connection.ThinkingSwitch.none)
      }
      Number("Frames per request", $connection.frames.asDouble, 1...12)
      Number("Context window (tokens)", $connection.contextWindow.asDouble, 4_000...4_000_000)
      Number("Longest reply (tokens)", $connection.maxReplyTokens.asDouble, 100...64_000)
      Number("Temperature", $connection.temperature, 0...2)
      Number("Give up after (seconds)", $connection.replyTimeout, 5...600)
      Number("Price in, per million", $connection.inputPrice, 0...1000)
      Number("Price in when reused", $connection.cachedPrice, 0...1000)
      Number("Price out, per million", $connection.outputPrice, 0...1000)
    }
    HStack {
      Button("Test") { test() }.disabled(isTesting)
      if isTesting { ProgressView().controlSize(.small) }
      Text(result).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
      Spacer()
      Button("Remove", role: .destructive, action: remove)
    }
  }
  private var place: Binding<KeyPlace> {
    Binding {
      switch connection.key {
      case .none: .none
      case .saved: .saved
      case .keychain: .keychain
      case .environment: .environment
      case .command: .command
      }
    } set: {
      switch $0 {
      case .none: connection.key = .none
      case .saved: connection.key = .saved
      case .keychain: connection.key = .keychain("")
      case .environment: connection.key = .environment("")
      case .command: connection.key = .command("")
      }
    }
  }
  private var source: Binding<String> {
    Binding {
      switch connection.key {
      case .keychain(let s), .environment(let s), .command(let s): s
      default: ""
      }
    } set: {
      switch connection.key {
      case .keychain: connection.key = .keychain($0)
      case .environment: connection.key = .environment($0)
      case .command: connection.key = .command($0)
      default: break
      }
    }
  }
  /// Sends one tiny request without a picture of the screen.
  private func test() {
    isTesting = true
    result = ""
    let connection = connection
    Task {
      let began = ContinuousClock.now
      do {
        var reply = ""
        let request = EngineRequest(system: "Reply with the single word OK.", turns: [Turn(role: .user, text: "Are you there?")])
        for try await event in try await connection.engine().reply(to: request) { if case .text(let text) = event { reply += text } }
        let seconds = (ContinuousClock.now - began) / .seconds(1)
        result = reply.isEmpty ? "It answered with nothing." : "Works. Answered in \(String(format: "%.1f", seconds)) s."
      } catch { result = error.localizedDescription }
      isTesting = false
    }
  }
}

private struct VoicePage: View {
  @ObservedObject var app: AppModel
  @State private var languages: [Locale] = []
  var body: some View {
    Section {
      Picker("Language", selection: $app.preferences.voice.language) {
        Text("Same as the Mac").tag("")
        ForEach(languages, id: \.identifier) { Text(Locale.current.localizedString(forIdentifier: $0.identifier) ?? $0.identifier).tag($0.identifier) }
      }
      Slider(value: $app.preferences.voice.pause, in: 0.3...2.5) { Text("Pause that ends a request: \(app.preferences.voice.pause, specifier: "%.1f") s") }
      Toggle("Filter out OpenDive’s own voice", isOn: $app.preferences.voice.cancelsEcho)
      Toggle("Light the Caps Lock key while listening", isOn: $app.preferences.voice.usesCapsLockLight)
      Toggle("Play a sound when listening starts and stops", isOn: $app.preferences.voice.sounds)
    } footer: { Text("Speech becomes text on this Mac. Sound is never sent anywhere. Dictation apps such as Wispr Flow also work in the text field.") }
    Section {
      Toggle("Speak replies", isOn: $app.preferences.voice.speaksReplies)
      Picker("Voice", selection: $app.preferences.voice.voice) {
        Text("Same as the Mac").tag("")
        ForEach(voices, id: \.identifier) { Text("\($0.name) (\($0.language))").tag($0.identifier) }
      }
      Slider(value: $app.preferences.voice.rate, in: 0.35...0.65) { Text("Speed") }
      Button("Listen to It") { app.voice.say("I can see your screen and I'm ready to help.") }
    }
    .task { languages = await Speech.languages() }
  }
  private var voices: [AVSpeechSynthesisVoice] {
    let code = String(AVSpeechSynthesisVoice.currentLanguageCode().prefix(2))
    return AVSpeechSynthesisVoice.speechVoices().filter { $0.language.hasPrefix(code) }.sorted { ($0.quality.rawValue, $1.name) > ($1.quality.rawValue, $0.name) }
  }
}

private struct MemoryPage: View {
  @ObservedObject var app: AppModel
  @State private var asks = false
  @State private var result = ""
  var body: some View {
    Section {
      Toggle("Let the model keep tasks and notes", isOn: Binding { !app.preferences.disabledTools.contains("tasks") } set: {
        if $0 { app.preferences.disabledTools.remove("tasks") } else { app.preferences.disabledTools.insert("tasks") }
      })
      Number("Notes for each task", $app.preferences.notesPerTask.asDouble, 1...500)
      Number("Words in a note", $app.preferences.wordsPerNote.asDouble, 50...50_000)
      Number("Words in lasting memory", $app.preferences.memoryWords.asDouble, 50...50_000)
      Number("Days to keep finished work (0 keeps it)", $app.preferences.keepDays.asDouble, 0...3650)
    } footer: { Text("Everything is kept in one file on this Mac. Tasks that aren’t finished are never removed.") }
    Section {
      Button("Show Tasks and Memory") { app.windows.showNotes(app) }
      Button("Erase Memory…", role: .destructive) { asks = true }
      if !result.isEmpty { Text(result).foregroundStyle(.secondary) }
    }
    .confirmationDialog("Erase memory, history and finished tasks?", isPresented: $asks) {
      Button("Erase", role: .destructive) {
        do {
          app.session.newConversation()
          try app.store.reset()
          result = "Erased."
        } catch { result = error.localizedDescription }
      }
    } message: { Text("Tasks that aren’t finished stay. This can’t be undone.") }
  }
}

private struct MacsPage: View {
  @ObservedObject var app: AppModel
  @ObservedObject var finder: RemoteFinder
  @State private var name = ""
  @State private var code = ""
  @State private var problem = ""
  var body: some View {
    Section {
      Toggle("Let a paired Mac use this one", isOn: Binding { app.preferences.allowsRemote } set: { app.allowRemote($0) })
      if app.preferences.allowsRemote, let code = PairingCode.read(nil) {
        LabeledContent("Pairing code") {
          HStack {
            Text(code).monospaced().textSelection(.enabled)
            Button("New Code") { app.allowRemote(true, newCode: true) }
          }
        }
      }
      if !app.remoteProblem.isEmpty { Text(app.remoteProblem).foregroundStyle(.red) }
    } header: { Text("This Mac") } footer: {
      Text("Anyone with the code, on the same network, can see and use this Mac while this is on. Press Escape twice or Stop to end it. A new code ends earlier pairings.")
    }
    Section("Macs you can use from here") {
      ForEach(app.preferences.remotes) { mac in
        HStack {
          Button { app.preferences.remote = app.preferences.remote == mac.id ? nil : mac.id } label: {
            Image(systemName: app.preferences.remote == mac.id ? "largecircle.fill.circle" : "circle")
          }.buttonStyle(.plain).accessibilityLabel("Work on \(mac.name)")
          Text(mac.name)
          if finder.isSearching { Text(finder.names.contains(mac.name) ? "Available" : "Not found").foregroundStyle(.secondary) }
          Spacer()
          Button("Remove") { app.unpair(mac) }
        }
      }
      // macOS asks for permission on the first search, so it only happens on request.
      if !finder.isSearching {
        Button("Look for Macs") { finder.start() }
      } else {
        Picker("Add", selection: $name) {
          Text(finder.names.isEmpty ? "No other Macs found" : "Choose a Mac").tag("")
          ForEach(finder.names.filter { $0 != RemoteHost.name }, id: \.self) { Text($0).tag($0) }
        }
      }
      if !name.isEmpty {
        TextField("Pairing code shown on \(name)", text: $code).monospaced()
        Button("Pair") {
          do {
            try app.pair(name, code: code)
            (name, code, problem) = ("", "", "")
          } catch { problem = error.localizedDescription }
        }.disabled(code.isEmpty)
      }
      if !problem.isEmpty { Text(problem).foregroundStyle(.red) }
    }
    .onDisappear { finder.stop() }
  }
}

private struct AdvancedPage: View {
  @ObservedObject var app: AppModel
  var body: some View {
    Section {
      Number("Most rounds in one job", $app.preferences.maxSteps.asDouble, 1...1000)
      Number("Most one job may cost, in dollars (0 for no limit)", $app.preferences.costLimit, 0...1000)
      Number("Start a fresh context at (% used)", $app.preferences.contextLimit.asDouble, 10...95)
    }
    Section("Log") {
      Button("Open Session Log") { app.windows.showLog(app) }
      Button("Show Log File in Finder") { NSWorkspace.shared.activateFileViewerSelecting([Log.defaultFile]) }
      Text(Log.defaultFile.path(percentEncoded: false)).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
    }
    if let connection = app.preferences.connection {
      Section("What the model is told") {
        Text(Instructions.text(for: connection, app.preferences, picture: CGSize(width: app.preferences.video.width, height: app.preferences.video.width * 10 / 16)))
          .font(.caption.monospaced()).textSelection(.enabled)
      }
    }
  }
}
