import AppKit
import Combine
import ServiceManagement
import SwiftUI

/// Joins the composer, the session, the voice and the Mac together.
@MainActor final class AppModel: ObservableObject {
  enum Form: Equatable {
    case hidden
    /// The text field, with what's going on underneath.
    case open
    /// The flower, while talking.
    case voice
    /// Only a small pill, while working out of the way.
    case pill
  }
  struct Notice: Equatable {
    enum Fix: Equatable { case openModels, openWelcome, carryOn(Int), none }
    var text: String
    var fix = Fix.none
  }

  @Published var preferences: Preferences { didSet { if preferences != oldValue { changed(from: oldValue) } } }
  @Published private(set) var isShown = false
  @Published private(set) var voiceState = Voice.State.off
  /// Words heard so far.
  @Published private(set) var heard = ""
  @Published private(set) var serverState = LocalServer.State.off
  @Published var notice: Notice?
  /// The text in the composer. Steps wait while it's being written.
  @Published var draft = "" { didSet { if draft != oldValue { editedAt = ProcessInfo.processInfo.systemUptime } } }
  /// Type instead of talking while voice is on.
  @Published var typesInVoice = false
  @Published private(set) var missing = Runner.Missing(screen: false, control: false)
  @Published private(set) var taskTitle = ""

  let store: WorkStore
  let runner: Runner
  let session: Session
  let voice = Voice()
  let hotKeys = HotKeys()
  let windows = Windows()
  let finder = RemoteFinder()
  private let hands: HandsSwitch
  private(set) var host: RemoteHost!
  private var away: RemoteHands?
  /// The paired Mac that is using this one.
  @Published private(set) var visitor: String?
  @Published private(set) var remoteProblem = ""
  private(set) lazy var panel = ComposerPanel(self)
  private var editedAt = 0.0
  private let capsLock = CapsLockLight()
  private var capsLockIsLit = false
  private let dock = DockIcon()
  private var resting: Task<Void, Never>?
  private var watching: Set<AnyCancellable> = []
  private var lastRequest = ""
  /// Earlier requests, newest last, for the up and down arrows.
  private var history = UserDefaults.standard.stringArray(forKey: "requests") ?? []
  private var place: Int?
  private var unsent = ""

  init() {
    var preferences = Preferences.load()
    if preferences.connections.isEmpty { preferences.connections = Connection.detected() }
    do { store = try WorkStore(url: WorkStore.defaultURL) } catch {
      Log.shared.add(.problem, "The saved work could not be opened: \(error.localizedDescription)")
      store = try! WorkStore()
    }
    self.preferences = preferences
    runner = Runner(preferences)
    hands = HandsSwitch(runner)
    session = Session(preferences, store: store, hands: hands)
    connect()
  }

  private func connect() {
    runner.practice = { [weak self] in self?.windows.practice }
    runner.ownWindows = { [weak self] in [self?.panel].compactMap { $0 } }
    runner.request = { [weak self] in self?.session.request ?? "" }
    runner.isComposing = { [weak self] in
      guard let self, self.panel.isKeyWindow, !self.draft.isEmpty else { return false }
      return ProcessInfo.processInfo.systemUptime - self.editedAt < 8
    }
    runner.home = { [weak self] in self?.panel.pointerHome }
    runner.watch.onStop = { [weak self] in Task { @MainActor in self?.stop() } }
    session.onSay = { [weak self] text in if self?.voice.isOn == true { self?.voice.say(text) } }
    session.onFinish = { [weak self] in self?.finished() }
    voice.onState = { [weak self] in self?.voiceChanged($0) }
    voice.onDraft = { [weak self] in self?.heard = $0 }
    voice.onRequest = { [weak self] in self?.spoke($0) }
    // The panel follows every change that can make it taller, shorter or disappear.
    for source in [session.objectWillChange, runner.objectWillChange] {
      source.receive(on: RunLoop.main).sink { [weak self] _ in self?.refresh() }.store(in: &watching)
    }
    host = RemoteHost(hands: runner, isFree: { [weak self] in self?.session.state == .idle }) { [weak self] coordinates, frames in
      self?.runner.visitor = (coordinates, frames)
    }
    host.onVisitor = { [weak self] name in
      guard let self else { return }
      visitor = name
      if name == nil {
        runner.visitor = nil
        Task { await self.runner.rest() }
      }
      refresh()
    }
    Task { for await state in await LocalServer.shared.states() { serverState = state } }
    apply()
  }

  // MARK: Starting

  func launch() {
    preferences.save()
    workOnChosenMac()
    if preferences.allowsRemote { allowRemote(true) }
    _ = try? store.prune(days: preferences.keepDays)
    if preferences.finishedSetup {
      if preferences.loadsModelAtLaunch { loadModel() }
    } else {
      windows.showWelcome(self)
    }
    if let id = store.interrupted.last, let task = try? store.task(id) {
      notice = Notice(text: "“\(task.title)” was cut off when OpenDive last stopped.", fix: .carryOn(id))
    }
    Log.shared.add(.info, "OpenDive \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "") started")
  }
  func quit() async {
    host.stop()
    away?.disconnect()
    session.stop()
    voice.stop()
    await runner.letGo()
    await runner.rest(now: true)
    await LocalServer.shared.stop()
  }

  private func changed(from old: Preferences) {
    preferences.save()
    apply()
    if old.showShortcut != preferences.showShortcut || old.stopShortcut != preferences.stopShortcut { registerShortcuts() }
    // Swapping the local model out frees its memory straight away.
    if old.connection?.kind == .local, preferences.connection?.kind != .local { Task { await LocalServer.shared.stop() } }
    if old.remote != preferences.remote || old.remotes != preferences.remotes { workOnChosenMac() }
    if old.dock != preferences.dock || old.topOffset != preferences.topOffset { panel.place(animated: true) }
  }
  private func apply() {
    session.preferences = preferences
    runner.preferences = preferences
    store.limits = preferences.limits
    voice.settings = preferences.voice
    voice.meter.response = preferences.bloom
    NSApp?.setActivationPolicy(preferences.showsInDock || windows.hasOpenWindow ? .regular : .accessory)
  }
  func registerShortcuts() {
    let shown = hotKeys.set(1, preferences.showShortcut) { [weak self] in self?.toggle() }
    let stop = hotKeys.set(2, preferences.stopShortcut) { [weak self] in self?.stop() }
    if !shown { notice = Notice(text: "\(preferences.showShortcut.text) is used by another app. Pick another shortcut in Settings.") }
    if !stop { notice = Notice(text: "\(preferences.stopShortcut.text) is used by another app. Pick another shortcut in Settings.") }
  }

  // MARK: The composer

  var form: Form {
    if !isShown { return session.state != .idle || visitor != nil ? .pill : .hidden }
    return voice.isOn && !typesInVoice ? .voice : .open
  }
  func toggle() {
    if isShown, panel.isKeyWindow || form == .voice { hide() } else { show() }
  }
  func show(voice wantsVoice: Bool? = nil) {
    isShown = true
    missing = .now
    refresh()
    if wantsVoice ?? preferences.voice.startsWithVoice, !voice.isOn { toggleVoice() }
    panel.takeFocus()
  }
  func hide() {
    isShown = false
    voice.stop()
    if !preferences.keepsWorkingWhenHidden { session.stop() }
    panel.giveUpFocus()
    refresh()
  }
  func refresh() {
    panel.showOrHide()
    dock.show(preferences.showsInDock && preferences.motion ? session.state : .idle)
  }

  // MARK: Requests

  func submit(_ text: String? = nil) {
    let text = (text ?? draft).trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return }
    missing = .now
    guard preferences.connection != nil else {
      notice = Notice(text: "Choose a model to continue.", fix: .openModels)
      return
    }
    // The other Mac has its own permissions.
    if missing.any, away == nil {
      notice = Notice(text: missing.screen ? "Allow OpenDive to see your screen." : "Allow OpenDive to control your Mac.", fix: .openWelcome)
      return
    }
    notice = nil
    draft = ""
    place = nil
    lastRequest = text
    history.removeAll { $0 == text }
    history = (history + [text]).suffix(50)
    UserDefaults.standard.set(history, forKey: "requests")
    resting?.cancel()
    session.submit(text)
    if preferences.keepsFocusInApp { panel.giveUpFocus() }
    refresh()
  }
  func carryOn(_ id: Int) {
    guard let task = try? store.task(id) else { return }
    submit("Carry on with task \(id): \(task.title). Read its notes first if it has any, and look at what's already done.")
  }
  /// Steps through earlier requests. What was being written comes back at the end.
  func recall(_ step: Int) -> Bool {
    guard !history.isEmpty, place != nil || step < 0 else { return false }
    if place == nil { unsent = draft }
    let next = (place ?? history.count) + step
    guard next >= 0 else { return true }
    place = next < history.count ? next : nil
    draft = place.map { history[$0] } ?? unsent
    return true
  }
  func retry() {
    notice = nil
    session.dismissProblem()
    if !lastRequest.isEmpty { submit(lastRequest) }
  }
  /// Stops the work first. With nothing to stop, it stops listening.
  func stop() {
    voice.hush()
    if visitor != nil { return host.dismiss() }
    if session.state != .idle {
      session.stop()
      cue(false)
    } else if voice.isOn {
      voice.stop()
    }
    refresh()
  }
  private func finished() {
    refresh()
    let wait = preferences.recording.saves ? preferences.recording.trailingSeconds : 0
    resting = Task {
      // Stay ready for a follow-up before letting the screen feed go.
      try? await Task.sleep(for: .seconds(max(wait, voice.isOn ? 60 : 8)))
      guard !Task.isCancelled, session.state == .idle else { return }
      await runner.rest()
    }
  }

  // MARK: Voice

  func toggleVoice() {
    if voice.isOn { return voice.stop() }
    typesInVoice = false
    Task { await voice.start() }
  }
  func toggleMute() { voice.setMuted(voiceState == .listening) }
  private func voiceChanged(_ state: Voice.State) {
    let was = voiceState
    voiceState = state
    if preferences.voice.usesCapsLockLight || capsLockIsLit {
      capsLockIsLit = state == .listening && preferences.voice.usesCapsLockLight
      capsLock.set(capsLockIsLit)
    }
    heard = ""
    if case .failed(let why) = state {
      notice = Notice(text: why)
      voice.stop()
    }
    if state == .listening, was == .starting { cue(true) }
    if state == .off, was == .listening || was == .muted { cue(false) }
    if state == .off { typesInVoice = false }
    refresh()
    if form == .open { panel.takeFocus() }
  }
  private func spoke(_ text: String) {
    heard = ""
    switch SpeechRequest.control(text) {
    case .stop: session.state == .idle ? voice.stop() : stop()
    case .pause where session.state == .working: session.pause()
    case .resume where session.state == .paused: session.resume()
    default: submit(text)
    }
  }
  private func cue(_ on: Bool) {
    guard preferences.voice.sounds else { return }
    NSSound(named: on ? "Pop" : "Bottle")?.play()
  }

  // MARK: Other Macs

  var workingOn: RemoteMac? { preferences.remotes.first { $0.id == preferences.remote } }
  private func workOnChosenMac() {
    session.stop()
    away?.disconnect()
    away = nil
    hands.current = runner
    guard let mac = workingOn else { return }
    do {
      let remote = try RemoteHands(mac) { [weak self] in self?.preferences.connection }
      away = remote
      hands.current = remote
    } catch { notice = Notice(text: error.localizedDescription) }
  }
  func pair(_ name: String, code: String) throws {
    let mac = preferences.remotes.first { $0.name == name } ?? RemoteMac(name: name)
    try PairingCode.write(try PairingCode.clean(code), for: mac.id)
    preferences.remotes.removeAll { $0.id == mac.id }
    preferences.remotes.append(mac)
  }
  func unpair(_ mac: RemoteMac) {
    if preferences.remote == mac.id { preferences.remote = nil }
    preferences.remotes.removeAll { $0.id == mac.id }
    try? PairingCode.write(nil, for: mac.id)
  }
  /// A new code ends every earlier pairing.
  func allowRemote(_ on: Bool, newCode: Bool = false) {
    remoteProblem = ""
    preferences.allowsRemote = on
    host.stop()
    guard on else { return }
    Task {
      do {
        if newCode || PairingCode.read(nil) == nil { try PairingCode.write(PairingCode.new(), for: nil) }
        objectWillChange.send()
        guard let code = PairingCode.read(nil) else { throw Problem("The pairing code could not be read.") }
        try await host.start(code: code)
      } catch {
        remoteProblem = error.localizedDescription
        preferences.allowsRemote = false
      }
    }
  }

  // MARK: Models

  func select(_ id: UUID) { preferences.selected = id }
  func loadModel() {
    guard let connection = preferences.connection, connection.kind == .local else { return }
    Task {
      do { _ = try await LocalServer.shared.engine(for: connection) } catch { notice = Notice(text: error.localizedDescription) }
    }
  }
  func unloadModel() {
    session.stop()
    Task { await LocalServer.shared.stop() }
  }

  // MARK: Starting with the Mac

  var opensAtLogin: Bool {
    get { SMAppService.mainApp.status == .enabled }
    set {
      objectWillChange.send()
      do { try newValue ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister() } catch {
        notice = Notice(text: "macOS did not change the login setting: \(error.localizedDescription)")
      }
    }
  }
  func checkPermissions() { missing = .now }
}

/// Settings, the log, notes and the welcome window.
@MainActor final class Windows: NSObject, NSWindowDelegate {
  private var open: [String: NSWindow] = [:]
  private weak var model: AppModel?
  var hasOpenWindow: Bool { open.values.contains(where: \.isVisible) }

  func showSettings(_ model: AppModel, page: SettingsPage? = nil) {
    if let page { UserDefaults.standard.set(page.rawValue, forKey: SettingsPage.key) }
    show("settings", "OpenDive Settings", CGSize(width: 760, height: 600), model) { SettingsView(app: model) }
  }
  func showLog(_ model: AppModel) {
    show("log", "Session Log", CGSize(width: 860, height: 620), model) { LogView(app: model) }
  }
  func showNotes(_ model: AppModel) {
    show("notes", "Tasks and Memory", CGSize(width: 820, height: 580), model) { NotesView(app: model) }
  }
  func showPractice(_ model: AppModel) {
    show("practice", "Practice", CGSize(width: 520, height: 760), model) { PracticeView(app: model) }
  }
  /// The practice window, while it's the one in use.
  var practice: NSWindow? { open["practice"].flatMap { $0.isVisible ? $0 : nil } }
  func showWelcome(_ model: AppModel) {
    show("welcome", "Welcome to OpenDive", CGSize(width: 640, height: 560), model, resizes: false) { WelcomeView(app: model) }
  }
  func isPinned(_ id: String) -> Bool { open[id]?.level == .floating }
  /// Keeps a window above the others, to watch it while OpenDive works.
  func pin(_ id: String, _ on: Bool) { open[id]?.level = on ? .floating : .normal }
  func closeWelcome() { open["welcome"]?.close() }

  private func show(_ id: String, _ title: String, _ size: CGSize, _ model: AppModel, resizes: Bool = true, @ViewBuilder _ content: () -> some View) {
    self.model = model
    let window =
      open[id]
      ?? {
        var style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable]
        // With the content under the title bar, SwiftUI leaves room for it once. Otherwise it does so twice.
        if resizes { style.formUnion([.resizable, .fullSizeContentView]) }
        let window = NSWindow(
          contentRect: CGRect(origin: .zero, size: size), styleMask: style,
          backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = title
        window.toolbarStyle = .unified
        window.delegate = self
        let host = NSHostingController(rootView: AnyView(content()))
        host.sizingOptions = []
        window.contentViewController = host
        window.setContentSize(size)
        window.center()
        if resizes { window.setFrameAutosaveName("OpenDive " + id) }
        open[id] = window
        return window
      }()
    NSApp.setActivationPolicy(.regular)
    NSApp.activate()
    window.makeKeyAndOrderFront(nil)
  }
  func windowWillClose(_ notification: Notification) {
    guard let id = open.first(where: { $0.value === notification.object as? NSWindow })?.key else { return }
    open[id] = nil
    if open.isEmpty, model?.preferences.showsInDock != true { NSApp.setActivationPolicy(.accessory) }
  }
}
