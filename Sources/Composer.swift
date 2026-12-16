import AppKit
import SwiftUI

/// The floating window the composer lives in. It takes typing without bringing OpenDive to the
/// front, so the app underneath stays active.
@MainActor final class ComposerPanel: NSPanel {
  private unowned let app: AppModel
  private let host: NSHostingView<ComposerView>
  private var content = CGSize(width: 600, height: 80)
  private var takesKeys = true
  private var dragStart: CGPoint?
  private var swipe = 0.0
  private var isLeaving = false
  static let margin = 30.0

  init(_ app: AppModel) {
    self.app = app
    host = NSHostingView(rootView: ComposerView(app: app, session: app.session, runner: app.runner))
    super.init(
      contentRect: CGRect(x: 0, y: 0, width: 660, height: 140), styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered, defer: false)
    (isOpaque, backgroundColor, hasShadow) = (false, .clear, false)
    (hidesOnDeactivate, isReleasedWhenClosed, becomesKeyOnlyIfNeeded) = (false, false, false)
    level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
    collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    animationBehavior = .none
    host.sizingOptions = []
    contentView = host
    host.rootView.resized = { [weak self] size in self?.fit(size) }
    title = "OpenDive"
  }
  override var canBecomeKey: Bool { takesKeys }
  override var canBecomeMain: Bool { false }

  // MARK: Showing

  func showOrHide() {
    if app.form == .hidden {
      guard isVisible, !isLeaving else { return }
      isLeaving = true
      slide(appears: false) { [weak self] in
        guard let self, self.isLeaving else { return }
        self.isLeaving = false
        self.orderOut(nil)
      }
    } else if !isVisible || isLeaving {
      isLeaving = false
      place(animated: false)
      orderFrontRegardless()
      slide(appears: true) {}
    }
  }
  /// Drops in from the top of the screen and leaves the same way.
  private func slide(appears: Bool, _ done: @escaping () -> Void) {
    guard app.preferences.motion, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
      alphaValue = 1
      return done()
    }
    let rest = frame
    let away = rest.offsetBy(dx: 0, dy: 34)
    if appears {
      alphaValue = 0
      setFrame(away, display: false)
    }
    NSAnimationContext.runAnimationGroup { context in
      context.duration = appears ? 0.26 : 0.16
      context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.3, 1)
      animator().alphaValue = appears ? 1 : 0
      animator().setFrame(appears ? rest : away, display: true)
    } completionHandler: {
      MainActor.assumeIsolated(done)
    }
  }
  func takeFocus() {
    guard app.form != .hidden else { return }
    takesKeys = true
    makeKeyAndOrderFront(nil)
    NotificationCenter.default.post(name: .composerFocus, object: nil)
  }
  /// Hands the keyboard back to the app in front, and stays on screen.
  func giveUpFocus() {
    guard isKeyWindow else { return }
    takesKeys = false
    let shown = app.form != .hidden
    orderOut(nil)
    if shown { orderFrontRegardless() }
    takesKeys = true
  }
  /// Swiping up with two fingers puts the composer away.
  override func sendEvent(_ event: NSEvent) {
    if event.type == .scrollWheel, event.momentumPhase.isEmpty {
      if event.phase == .began { swipe = 0 }
      swipe += event.isDirectionInvertedFromDevice ? event.scrollingDeltaY : -event.scrollingDeltaY
      if event.phase == .changed, swipe < -60, abs(event.scrollingDeltaX) < abs(event.scrollingDeltaY) {
        swipe = .infinity
        app.hide()
        return
      }
    }
    super.sendEvent(event)
  }
  override func cancelOperation(_ sender: Any?) { app.hide() }

  // MARK: Placing

  private func fit(_ size: CGSize) {
    guard size.width > 1, abs(size.height - content.height) > 0.5 || abs(size.width - content.width) > 0.5 else { return }
    content = size
    place(animated: false)
  }
  private var area: CGRect {
    let screen = (isVisible ? self.screen : nil) ?? NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
    return screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
  }
  /// The composer's own frame on screen, without the room around it for shadows.
  var bodyFrame: CGRect { frame.insetBy(dx: Self.margin, dy: Self.margin) }
  var pointerHome: CGPoint? { isVisible ? CGPoint(x: frame.midX, y: frame.maxY - Self.margin - 28) : nil }

  func place(animated: Bool) {
    let area = area
    let x: Double
    switch app.preferences.dock {
    case .left: x = area.minX + 16 - Self.margin
    case .center: x = area.midX - content.width / 2
    case .right: x = area.maxX - content.width - 16 + Self.margin
    }
    let top = area.maxY - app.preferences.topOffset + Self.margin
    let target = CGRect(x: x, y: top - content.height, width: content.width, height: content.height).integral
    setFrame(target, display: true, animate: animated)
  }
  /// Follows the pointer while dragged, then settles at the nearest of left, centre and right.
  func drag(ended: Bool) {
    let mouse = NSEvent.mouseLocation
    let start = dragStart ?? CGPoint(x: mouse.x - frame.minX, y: mouse.y - frame.minY)
    dragStart = ended ? nil : start
    setFrameOrigin(CGPoint(x: mouse.x - start.x, y: mouse.y - start.y))
    guard ended else { return }
    let area = area
    let third = (frame.midX - area.minX) / area.width
    let offset = max(0, min(area.height * 0.8, area.maxY - (frame.maxY - Self.margin)))
    app.preferences.topOffset = offset < 40 ? 12 : offset.rounded()
    app.preferences.dock = third < 0.33 ? .left : third > 0.67 ? .right : .center
    place(animated: true)
  }
}

extension Notification.Name {
  static let composerFocus = Notification.Name("OpenDive composer focus")
}

struct ComposerView: View {
  @ObservedObject var app: AppModel
  @ObservedObject var session: Session
  @ObservedObject var runner: Runner
  var resized: (CGSize) -> Void = { _ in }
  @Namespace private var glass
  @FocusState private var focused: Bool
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private var spring: Animation? {
    app.preferences.motion && !reduceMotion ? .spring(response: 0.36, dampingFraction: 0.78) : nil
  }

  var body: some View {
    GlassEffectContainer(spacing: 14) {
      VStack(spacing: 10) {
        switch app.form {
        case .hidden: EmptyView()
        case .open:
          field
          if app.voiceState != .off { listening }
          activity
        case .voice: voice
        case .pill: pill(compact: true)
        }
        if app.form != .pill { cards }
      }
    }
    .frame(width: 540)
    .padding(ComposerPanel.margin)
    .fixedSize()
    .onGeometryChange(for: CGSize.self, of: \.size) { resized($0) }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    .animation(spring, value: app.form)
    .animation(spring, value: session.state)
    .animation(spring, value: session.answer)
    .animation(spring, value: runner.stopped)
    .onReceive(NotificationCenter.default.publisher(for: .composerFocus)) { _ in focused = true }
  }

  // MARK: Typing

  private var field: some View {
    HStack(spacing: 12) {
      AppMenuButton(app: app, session: session)
      TextField("", text: $app.draft, prompt: Text(prompt).foregroundStyle(.primary.opacity(0.55)), axis: .vertical)
        .textFieldStyle(.plain).font(.system(size: 19)).lineLimit(1...7).focused($focused)
        .onSubmit { app.submit() }
        .onKeyPress(.upArrow) { app.draft.contains("\n") ? .ignored : app.recall(-1) ? .handled : .ignored }
        .onKeyPress(.downArrow) { app.draft.contains("\n") ? .ignored : app.recall(1) ? .handled : .ignored }
        .onKeyPress(.escape) {
          app.hide()
          return .handled
        }
      ThinkingGauge(app: app)
      Button { app.toggleVoice() } label: {
        if app.voiceState == .listening { VoiceBars(meter: app.voice.meter) } else {
          Image(systemName: app.voiceState == .muted ? "mic.slash" : "mic").font(.system(size: 18, weight: .medium)).frame(width: 24)
        }
      }
      .buttonStyle(.plain).help(app.voice.isOn ? "Stop listening" : "Talk to OpenDive")
      .accessibilityLabel(app.voice.isOn ? "Stop listening" : "Talk")
      if session.state != .idle { StopButton(size: 30) { app.stop() } }
    }
    .padding(.horizontal, 16).padding(.vertical, 13)
    .contentShape(RoundedRectangle(cornerRadius: 28))
    .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 28, style: .continuous))
    .glassEffectID("main", in: glass)
    .overlay {
      RoundedRectangle(cornerRadius: 28, style: .continuous)
        .strokeBorder(Color(red: 0.18, green: 0.6, blue: 0.98).opacity(focused ? 0.95 : 0), lineWidth: 2.5)
        .animation(.easeOut(duration: 0.15), value: focused)
    }
    .gesture(move)
  }
  private var prompt: String {
    switch session.state {
    case .idle: app.workingOn.map { "Ask OpenDive to use \($0.name)" } ?? "Ask OpenDive"
    case .working: "Change or add something"
    case .paused: "Say what to do next"
    }
  }
  private var move: some Gesture {
    DragGesture(minimumDistance: 6, coordinateSpace: .global)
      .onChanged { _ in app.panel.drag(ended: false) }
      .onEnded { _ in app.panel.drag(ended: true) }
  }

  // MARK: Talking

  private var voice: some View {
    VStack(spacing: -12) {
      Button { app.toggleMute() } label: {
        Bloom(meter: app.voice.meter, isThinking: session.isThinking, isQuiet: app.voiceState == .muted, motion: app.preferences.motion)
      }
      .buttonStyle(.plain).help(app.voiceState == .muted ? "Unmute" : "Mute").accessibilityLabel("Microphone")
      .gesture(move).zIndex(1)
      pill(compact: false)
    }
  }
  private var listening: some View {
    HStack(spacing: 8) {
      VoiceBars(meter: app.voice.meter)
      Text(app.heard.isEmpty ? voiceText : app.heard).lineLimit(2)
    }
    .font(.callout).padding(.horizontal, 14).padding(.vertical, 8).glassEffect(.regular, in: Capsule())
  }
  private var voiceText: String {
    switch app.voiceState {
    case .starting: "Starting voice"
    case .muted: "Microphone muted"
    case .listening: "Listening"
    case .off, .failed: "Voice is off"
    }
  }

  // MARK: What's going on

  @ViewBuilder private var activity: some View { if session.state != .idle || app.visitor != nil { pill(compact: false) } }

  private var title: String {
    if runner.isChecking { return "Checking this step for safety" }
    if let visitor = app.visitor, session.state == .idle { return "\(visitor) is using this Mac" }
    if app.serverState == .starting { return "Loading the model" }
    if app.form == .voice, !app.heard.isEmpty { return app.heard }
    if session.isSlow { return "Waiting for \(app.preferences.connection?.name ?? "the model")" }
    if session.state == .idle { return app.voiceState == .off ? "" : voiceText }
    if !session.status.isEmpty { return session.status }
    return session.isThinking ? "Thinking" : "Working"
  }
  private func pill(compact: Bool) -> some View {
    HStack(spacing: 10) {
      Shimmer(text: title, active: session.state == .working && app.preferences.motion && !reduceMotion)
        .font(.system(size: 16, weight: .medium)).lineLimit(compact ? 1 : 2)
        .contentTransition(.opacity)
      if session.state == .working || session.state == .paused {
        RoundButton(session.state == .paused ? "play.fill" : "pause.fill", session.state == .paused ? "Carry on" : "Pause") {
          session.state == .paused ? session.resume() : session.pause()
        }
      }
      if app.form == .voice {
        RoundButton("keyboard", "Type instead") {
          app.typesInVoice = true
          app.refresh()
          app.panel.takeFocus()
        }
      }
      if app.form != .open || app.visitor != nil { StopButton(size: 28) { app.stop() } }
    }
    .padding(.leading, 18).padding(.trailing, app.form == .open ? 12 : 8).padding(.vertical, 8)
    .frame(minHeight: 42)
    .glassEffect(.regular.interactive(), in: Capsule())
    .glassEffectID(compact ? "main" : "pill", in: glass)
    .onTapGesture { if compact { app.show(voice: false) } }
    .gesture(move)
    .fixedSize(horizontal: title.count < 52, vertical: true)
  }

  // MARK: Cards

  @ViewBuilder private var cards: some View {
    if let stop = runner.stopped {
      Card(icon: "hand.raised.fill", tint: .orange) {
        VStack(alignment: .leading, spacing: 10) {
          Text("OpenDive wants to \(stop.step)").fontWeight(.semibold)
          Text(stop.reason).foregroundStyle(.secondary)
          HStack {
            Button("Don’t allow") { runner.settle(false) }.buttonStyle(.glass)
            Button("Allow once") { runner.settle(true) }.buttonStyle(.glassProminent)
          }
        }
      }
    } else if let notice = app.notice {
      Card(icon: "exclamationmark.circle.fill", tint: .yellow, close: { app.notice = nil }) {
        HStack {
          Text(notice.text)
          Spacer(minLength: 8)
          switch notice.fix {
          case .openModels: Button("Choose") { app.windows.showSettings(app, page: .models) }.buttonStyle(.glass)
          case .openWelcome: Button("Set up") { app.windows.showWelcome(app) }.buttonStyle(.glass)
          case .carryOn(let id): Button("Carry on") { app.carryOn(id) }.buttonStyle(.glass)
          case .none: EmptyView()
          }
        }
      }
    } else if let problem = session.problem {
      Card(icon: "exclamationmark.circle.fill", tint: .yellow, close: { session.dismissProblem() }) {
        HStack {
          Text(problem)
          Spacer(minLength: 8)
          Button("Try again") { app.retry() }.buttonStyle(.glass)
        }
      }
    } else if !session.answer.isEmpty {
      Card(close: { session.dismissAnswer() }) { Text(session.answer.withLinks).textSelection(.enabled) }
    }
  }
}

// MARK: Parts

private struct Card<Content: View>: View {
  var icon: String?
  var tint = Color.white
  var close: (() -> Void)?
  @ViewBuilder var content: Content
  var body: some View {
    HStack(alignment: .top, spacing: 10) {
      if let icon { Image(systemName: icon).foregroundStyle(tint).padding(.top, 1) }
      content.frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
      if let close { RoundButton("xmark", "Close", size: 20, action: close) }
    }
    .font(.system(size: 14)).padding(14)
    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    .transition(.opacity.combined(with: .move(edge: .top)))
  }
}

struct RoundButton: View {
  let icon: String
  let label: String
  var size = 28.0
  let action: () -> Void
  init(_ icon: String, _ label: String, size: Double = 28, action: @escaping () -> Void) {
    (self.icon, self.label, self.size, self.action) = (icon, label, size, action)
  }
  var body: some View {
    Button(action: action) {
      Image(systemName: icon).font(.system(size: size * 0.42, weight: .semibold)).frame(width: size, height: size)
        .background(.primary.opacity(0.1), in: Circle()).contentShape(Circle())
    }.buttonStyle(.plain).help(label).accessibilityLabel(label)
  }
}
private struct StopButton: View {
  var size: Double
  let action: () -> Void
  var body: some View {
    Button(action: action) {
      RoundedRectangle(cornerRadius: size * 0.1).stroke(.black.opacity(0.75), lineWidth: size * 0.075)
        .frame(width: size * 0.36, height: size * 0.36).frame(width: size, height: size)
        .background(.white, in: Circle()).contentShape(Circle())
    }.buttonStyle(.plain).help("Stop (Esc twice)").accessibilityLabel("Stop")
  }
}

/// Text with a light passing over it while work is going on.
struct Shimmer: View {
  let text: String
  var active = true
  var body: some View {
    TimelineView(.animation(minimumInterval: 1 / 30, paused: !active)) { context in
      let t = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 2.2) / 2.2 * 1.8 - 0.4
      Text(text).foregroundStyle(
        active
          ? AnyShapeStyle(
            LinearGradient(
              stops: [
                .init(color: .primary.opacity(0.55), location: max(0, min(1, t - 0.25))),
                .init(color: .primary, location: max(0, min(1, t))),
                .init(color: .primary.opacity(0.55), location: max(0, min(1, t + 0.25))),
              ], startPoint: .leading, endPoint: .trailing)) : AnyShapeStyle(.primary.opacity(0.85)))
    }
  }
}

/// How much the model thinks before it acts. Click to change, or ⌘1 to ⌘4.
private struct ThinkingGauge: View {
  @ObservedObject var app: AppModel
  private static let levels = Connection.Thinking.allCases
  private var level: Int { app.preferences.connection.flatMap { Self.levels.firstIndex(of: $0.thinking) } ?? 0 }
  var body: some View {
    Button { set((level + 1) % Self.levels.count) } label: {
      HStack(alignment: .bottom, spacing: 2.5) {
        ForEach(1..<Self.levels.count, id: \.self) { i in
          Capsule().fill(.primary.opacity(i <= level ? 0.9 : 0.22)).frame(width: 3.5, height: 5 + Double(i) * 3.5)
        }
      }.frame(width: 22, height: 22).contentShape(Rectangle())
    }
    .buttonStyle(.plain).help("Thinking: \(Self.levels[level].rawValue)").accessibilityLabel("Thinking, \(Self.levels[level].rawValue)")
    .background {
      ForEach(Self.levels.indices, id: \.self) { i in
        Button("") { set(i) }.keyboardShortcut(KeyEquivalent(Character(String(i + 1)))).opacity(0)
      }
    }
  }
  private func set(_ level: Int) {
    guard let i = app.preferences.connections.firstIndex(where: { $0.id == app.preferences.connection?.id }) else { return }
    app.preferences.connections[i].thinking = Self.levels[level]
  }
}

/// The small flower at the left: everything else is in its menu. The ring shows how full the
/// model's context is.
struct AppMenuButton: View {
  @ObservedObject var app: AppModel
  @ObservedObject var session: Session
  private var share: Double {
    guard let total = app.preferences.connection?.contextWindow, total > 0 else { return 0 }
    return min(1, Double(session.contextUsed) / Double(total))
  }
  var body: some View {
    Menu { AppMenu(app: app, session: session) } label: {
      ZStack {
        BloomShape(swell: 0.1).fill(Color(red: 0.2, green: 0.6, blue: 0.97).gradient).frame(width: 22, height: 22)
        Circle().stroke(.primary.opacity(0.12), lineWidth: 2).frame(width: 30, height: 30)
        Circle().trim(from: 0, to: share).stroke(share > 0.7 ? .orange : Color(red: 0.2, green: 0.6, blue: 0.97), style: StrokeStyle(lineWidth: 2, lineCap: .round))
          .rotationEffect(.degrees(-90)).frame(width: 30, height: 30)
      }.contentShape(Circle())
    }
    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
    .help(app.preferences.connection.map { "\($0.name). \(AppMenu.context(session, $0))" } ?? "Choose a model")
    .accessibilityLabel("OpenDive menu")
  }
}

struct AppMenu: View {
  @ObservedObject var app: AppModel
  @ObservedObject var session: Session
  static func context(_ session: Session, _ connection: Connection) -> String {
    let used = session.contextUsed.formatted(.number.notation(.compactName))
    let total = connection.contextWindow.formatted(.number.notation(.compactName))
    let cost = session.cost > 0 ? ", " + session.cost.formatted(.currency(code: "USD").precision(.fractionLength(session.cost < 0.1 ? 4 : 2))) : ""
    return "\(used) of \(total) tokens used\(cost)"
  }
  var body: some View {
    if let connection = app.preferences.connection { Text(Self.context(session, connection)) }
    Picker("Model", selection: Binding { app.preferences.connection?.id } set: { if let id = $0 { app.select(id) } }) {
      ForEach(app.preferences.connections) { Text($0.name).tag(UUID?.some($0.id)) }
    }
    if let i = app.preferences.connections.firstIndex(where: { $0.id == app.preferences.connection?.id }) {
      Picker("Thinking", selection: $app.preferences.connections[i].thinking) {
        ForEach(Connection.Thinking.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
      }
      if app.preferences.connections[i].kind == .local {
        switch app.serverState {
        case .ready: Button("Unload Model") { app.unloadModel() }
        case .starting: Text("Loading the model")
        case .off, .failed: Button("Load Model") { app.loadModel() }
        }
      }
    }
    if !app.preferences.remotes.isEmpty {
      Picker("Work On", selection: $app.preferences.remote) {
        Text("This Mac").tag(UUID?.none)
        ForEach(app.preferences.remotes) { Text($0.name).tag(UUID?.some($0.id)) }
      }
    }
    Divider()
    Button("New Conversation") { session.newConversation() }
    Button("Clear Drawings") { app.runner.surfaces.clearAll() }
    Divider()
    Button("Tasks and Memory") { app.windows.showNotes(app) }
    Button("Session Log") { app.windows.showLog(app) }
    Button("Practice") { app.windows.showPractice(app) }
    Button("Settings…") { app.windows.showSettings(app) }.keyboardShortcut(",")
    Divider()
    Button("Quit OpenDive") { NSApp.terminate(nil) }.keyboardShortcut("q")
  }
}
