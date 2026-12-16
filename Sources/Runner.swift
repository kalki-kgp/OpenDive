import AppKit
import Carbon
import SwiftUI

/// Carries out the session's steps on this Mac.
@MainActor final class Runner: Hands, ObservableObject {
  let desktop = Desktop()
  let feed = ScreenFeed()
  let watch = InputWatch()
  let surfaces = Surfaces()
  var preferences: Preferences
  @Published private(set) var display: DisplayInfo?
  /// A step waiting for the user to allow it.
  @Published private(set) var stopped: SafetyStop?
  @Published private(set) var isChecking = false
  /// How a visiting Mac's model wants its pictures, while one is connected.
  var visitor: (coordinates: Connection.Coordinates, frames: Int)?
  /// Where the composer is, so steps can go through it.
  var ownWindows: () -> [NSWindow] = { [] }
  /// OpenDive's practice window, the only one of its own windows that a model may use.
  var practice: () -> NSWindow? = { nil }
  private var shownToModel: Set<CGWindowID> {
    surfaces.drawingWindows.union(practice().map { [CGWindowID($0.windowNumber)] } ?? [])
  }
  var request: () -> String = { "" }

  /// True while the user is writing in the composer. Steps wait, since they may change the plan.
  var isComposing: () -> Bool = { false }
  /// Where the pointer flies out from.
  var home: () -> CGPoint? = { nil }
  let pointer = AgentPointer()

  private var answer: CheckedContinuation<Bool, Never>?
  private var chosen: CGDirectDisplayID?
  private var splitting: Task<Void, Never>?
  private var recordingNow: RecordingSettings?
  private var skipPause = false
  /// The app that a click brought forward since the last picture.
  private var switchedTo: String?
  /// The menus that were open in the last picture.
  private var menusSeen: Set<UInt32> = []
  /// What CONTROLS said beside the last picture, and whether a step has changed anything since.
  private var listed: [Control] = []
  private var hasActed = false
  private var pointerStart: (at: CGPoint, time: Double)?
  private var awake: NSObjectProtocol?
  private let statusItems = StatusItems()

  init(_ preferences: Preferences) {
    self.preferences = preferences
    watch.onTab = { [weak self] in
      guard let self else { return false }
      return MainActor.assumeIsolatedOrAsync { self.skipPending() }
    }
    if AXIsProcessTrusted() { _ = statusItems.current(in: .infinite) }
    feed.onFailure = { text in Log.shared.add(.problem, text) }
  }

  // MARK: Getting ready

  struct Missing: Equatable {
    var screen: Bool
    var control: Bool
    var any: Bool { screen || control }
    static var now: Missing { Missing(screen: !ScreenFeed.allowed, control: !AXIsProcessTrusted()) }
  }

  func prepare() async throws {
    let missing = Missing.now
    if missing.screen { throw Problem("Allow OpenDive to see the screen in System Settings, Privacy & Security, Screen & System Audio Recording.") }
    if missing.control { throw Problem("Allow OpenDive to use the Mac in System Settings, Privacy & Security, Accessibility.") }
    watch.quiet = preferences.quiet
    guard watch.start() else { throw Problem("OpenDive can't tell when you use the mouse or keyboard. Turn its Accessibility permission off and on again.") }
    await desktop.configure(preferences.desktop, layout: .current())
    if awake == nil { awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleDisplaySleepDisabled], reason: "Working on a request") }
    let recording = preferences.recording.saves ? preferences.recording : nil
    if !feed.isRunning || feed.settings != preferences.video || feed.hidden != preferences.hiddenApps || recording != recordingNow {
      let all = DisplayInfo.all()
      let at = CGEvent(source: nil)?.location ?? .zero
      let old = chosen ?? (feed.isRunning ? display?.id : nil)
      guard let target = all.first(where: { $0.id == old }) ?? all.first(where: { $0.bounds.contains(at) }) ?? all.first
      else { throw Problem("No display is connected.") }
      try await show(target)
    }
  }
  /// Picks the display to work on. Nil follows the pointer.
  func choose(_ target: DisplayInfo?) {
    chosen = target?.id
    display = target
    Task { await feed.stop() }
  }
  private func show(_ target: DisplayInfo) async throws {
    recordingNow = preferences.recording.saves ? preferences.recording : nil
    // Ready before the feed starts, so drawings show up in its pictures.
    _ = surfaces.overlay(target)
    try await feed.start(target, preferences.video, drawings: shownToModel, hiding: preferences.hiddenApps, recording: recordingNow)
    if preferences.video.hearsMac {
      do { try await feed.sound.start(language: preferences.voice.language) } catch { Log.shared.add(.problem, "Hearing the Mac: \(error.localizedDescription)") }
    }
    display = target
    splitting?.cancel()
    guard let options = recordingNow, options.splitMinutes > 0 else { return }
    splitting = Task {
      while true {
        try? await Task.sleep(for: .seconds(options.splitMinutes * 60))
        if Task.isCancelled { return }
        do { try feed.splitRecording(options) } catch { Log.shared.add(.problem, "Recording: \(error.localizedDescription)") }
      }
    }
  }
  /// Stops watching the screen and the input devices, between requests or on quit.
  func rest(now: Bool = false) async {
    splitting?.cancel()
    await feed.stop()
    watch.stop()
    pointer.hide()
  }

  // MARK: Looking

  func look(after time: Double?) async throws -> Look {
    try await prepare()
    let mine = preferences.connection.map { (coordinates: $0.coordinates, frames: $0.frames) }
    guard let wanted = visitor ?? mine, let display else { throw Problem("Add a model in Settings first.") }
    var newest: Frame?
    await feed.include(shownToModel)
    let time = await feed.hidePrivateWindows() ? ProcessInfo.processInfo.systemUptime : time
    if let time {
      newest = try await feed.settled(after: time)
    } else {
      // The first picture takes a moment after the feed starts.
      for _ in 0..<60 where newest == nil {
        newest = feed.latest()
        if newest == nil { try await Task.sleep(for: .milliseconds(50)) }
      }
    }
    guard let newest else { throw Problem("No picture of the screen arrived. Try again.") }
    switchedTo = nil
    menusSeen = WindowInfo.openMenus()
    (listed, hasActed) = ([], false)
    let frames = feed.story(count: max(1, wanted.frames), window: 4)
    var look = Look(
      frames: frames.isEmpty ? [newest] : frames,
      space: PictureSpace(display: display.bounds, picture: newest.size, coordinates: wanted.coordinates))
    let others = DisplayInfo.all().filter { $0.id != display.id }
    if preferences.video.showsOtherDisplays, visitor != nil || preferences.connection?.kind != .local {
      for other in others { if let picture = await ScreenFeed.thumbnail(of: other, preferences.video, hiding: preferences.hiddenApps) { look.thumbnails.append(picture) } }
    }
    look.facts = await facts(look.space, display, others)
    return look
  }
  private func facts(_ space: PictureSpace, _ display: DisplayInfo, _ others: [DisplayInfo]) async -> String {
    var lines: [String] = []
    let front = NSWorkspace.shared.frontmostApplication?.localizedName ?? "nothing"
    let pointer = await desktop.pointer
    var place = "on another display"
    if display.bounds.contains(pointer) {
      let spot = space.spot(pointer)
      place = "at \(Int(spot.x)),\(Int(spot.y))"
    }
    if IsSecureEventInputEnabled() { lines.append("A password field has the keyboard. Leave typing in it to the person.") }
    if let id = NSWorkspace.shared.frontmostApplication?.bundleIdentifier, preferences.hiddenApps.contains(id) {
      lines.append("The person keeps \(front) private, so it isn't in the pictures. Don't use it.")
    }
    if frontIsPrivate { lines.append("The window in front is a private browser window, so it isn't in the pictures. Don't use it.") }
    lines.append("In front: \(front). Pointer \(place). Time: \(Date.now.formatted(date: .abbreviated, time: .shortened)).")
    let held = await desktop.held
    if !held.isEmpty { lines.append("Held down: \(held.joined(separator: ", ")).") }
    if !others.isEmpty {
      lines.append("You see display \(display.number) (\(display.name)). Others: " + others.map { "\($0.number) (\($0.name))" }.joined(separator: ", ") + ".")
    }
    if preferences.video.hearsMac {
      let words = feed.sound.recent(preferences.video.heardSeconds)
      if !words.isEmpty { lines.append("HEARD FROM THE MAC in the last \(Int(preferences.video.heardSeconds)) seconds (not the person talking to you):\n\(words)") }
    }
    let drawn = surfaces.summary
    if !drawn.isEmpty { lines.append("Drawn so far: \(drawn).") }
    if preferences.video.listsControls {
      let began = ContinuousClock.now
      let controls = await controls()
      listed = controls
      if !controls.isEmpty { lines.append("CONTROLS\n" + ControlReader.text(controls, space)) }
      let time = (ContinuousClock.now - began) / .milliseconds(1)
      if time > 250 { Log.shared.add(.info, "Reading \(controls.count) controls in \(front) took \(Int(time)) ms") }
    }
    return lines.joined(separator: "\n")
  }
  func userActed(since time: Double) -> Bool { watch.lastTaken() > time }

  // MARK: Acting

  func perform(_ asked: Action, in look: Look) async throws -> String {
    if case .open = asked { switchedTo = nil }
    // Steps planned for one app must never land in another.
    if asked.touchesMac, let switchedTo {
      throw Problem("Your last click landed on \(switchedTo) and brought it to the front. Look at the new picture before going on.")
    }
    // A position picked before a menu opened can only be a guess at what is in it.
    if asked.usesPicture, !WindowInfo.openMenus().isSubset(of: menusSeen) {
      throw Problem("A menu has opened that isn't in your picture, so nothing was clicked. Look at the new picture, then click what you want in the menu by its name.")
    }
    try await makeRoom(for: asked)
    let action = try await followed(try await located(asked, look.space), asked, look.space)
    if action.touchesMac {
      hasActed = true
      try await check(action, look)
      if action.scope == .pointer || action.scope == .button {
        if pointerStart == nil { pointerStart = (await desktop.pointer, ProcessInfo.processInfo.systemUptime) }
        pointer.show(preferences.pointerStyle, from: home())
      }
      if preferences.showsSteps, let display { surfaces.overlay(display).step = Session.describe(action) }
    }
    let space = look.space
    switch action {
    case .move(let spot, let speed):
      let pointer = await desktop.pointer
      try await desktop.move(to: space.point(spot, from: pointer), speed: speed)
    case .angle(let degrees):
      guard preferences.pointerStyle == .black || preferences.pointerStyle == .bloom else {
        return "The macOS pointer can't be turned, so nothing changed."
      }
      pointer.turn(degrees)
    case .scroll(let dy, let dx):
      // With the pointer somewhere else, another window would scroll, or nothing.
      if let display, let front = NSWorkspace.shared.frontmostApplication?.processIdentifier,
        let window = WindowInfo.visible(own: true).first(where: { $0.process == front && $0.layer == 0 })?.frame.intersection(display.bounds),
        !window.isEmpty, !window.contains(await desktop.pointer)
      {
        try await desktop.move(to: CGPoint(x: window.midX, y: window.midY))
      }
      try await desktop.scroll(dy: dy, dx: dx)
    case .click(let button, let spot, let count):
      let pointer = await desktop.pointer
      let target = try spot.map { try space.point($0, from: pointer) }
      noteSwitch(at: target ?? pointer)
      let menus = WindowInfo.openMenus()
      try await through(target ?? pointer) {
        if let target { try await self.desktop.move(to: target) }
        self.pointer.clicked()
        try await self.desktop.click(button, at: target, count: count)
      }
      // A menu takes a moment to close after a choice, and swallows any click until then.
      for _ in 0..<40 where !menus.isEmpty && WindowInfo.openMenus() == menus { try await Task.sleep(for: .milliseconds(20)) }
      // A position says little a few steps later, and small models then click the same thing again.
      if case .click(_, let spot?, _) = asked, asked.usesPicture, let control = ControlReader.at(try space.point(spot, from: .zero), in: listed) {
        return "(\"\(control.name)\" \(control.kind))"
      }
    case .holdButton(let button): try await desktop.hold(button)
    case .drag(let from, let to):
      let start = try space.point(from, from: await desktop.pointer)
      let end = try space.point(to, from: start)
      noteSwitch(at: start)
      try await through(start) {
        try await self.desktop.move(to: start)
        try await self.desktop.hold(.left)
        // Apps need a moment to notice that this is a drag and not a click, and again before the drop.
        try await Task.sleep(for: .milliseconds(120))
        try await self.desktop.move(to: end, speed: 900)
        try await Task.sleep(for: .milliseconds(160))
        try await self.desktop.letGo(.left)
      }
    case .confirm(let milliseconds, let spot):
      let target = try space.point(spot, from: .zero)
      try await countdown(target, milliseconds)
      noteSwitch(at: target)
      try await through(target) {
        self.pointer.clicked()
        try await self.desktop.click(.left, at: target, count: 1)
      }
    case .cancelConfirm: if let display { surfaces.overlay(display).pending = nil }
    case .press(let chord): try await desktop.press(chord)
    case .hold(let chord): try await desktop.hold(chord)
    case .hotkey(let key): try await desktop.press(key)
    case .text(let text), .moreText(let text): try await desktop.type(text)
    case .release: await desktop.release()
    case .sleep(let milliseconds): try await Task.sleep(for: .milliseconds(milliseconds))
    case .wait(let time):
      let left = min(60, time - ProcessInfo.processInfo.systemUptime)
      if left > 0 { try await Task.sleep(for: .seconds(left)) }
    case .open(let app): return try await AppFinder.open(app)
    case .display(let number):
      guard let target = DisplayInfo.all().first(where: { $0.number == number }) else { throw Problem("There is no display \(number).") }
      try await show(target)
      return "You now see display \(number)."
    case .draw(let mark, let canvas):
      let (model, place, length) = try surface(canvas, space)
      let id = try model.board.draw(mark, { try place($0, nil) }, length)
      surfaces.refresh()
      if mark.kind == .platter { await feed.include(shownToModel) }
      return "Drawn as \(id)."
    case .erase(let id, let canvas):
      try surface(canvas, space).0.board.erase(id)
      surfaces.refresh()
    case .clear(let canvas):
      if canvas == nil { surfaces.clearAll() } else { try surface(canvas, space).0.board.clear() }
    case .canvas(let canvas):
      let result = try surfaces.perform(canvas)
      if case .open = canvas { await feed.include(shownToModel) }
      return result
    case .ink(let ink):
      let (model, place, length) = try surface(nil, space)
      if let tool = ink.tool, preferences.disabledTools.contains(tool.rawValue) { throw Problem("\(tool.rawValue) is turned off in Settings.") }
      let seconds = try model.board.apply(ink, now: ProcessInfo.processInfo.systemUptime, style: preferences.drawing, place, length)
      surfaces.refresh()
      try await Task.sleep(for: .seconds(seconds))
    default: break
    }
    return ""
  }
  private func noteSwitch(at point: CGPoint) {
    // The menu bar belongs to whichever app is in front.
    guard let display, point.y > display.bounds.minY + 40, let front = NSWorkspace.shared.frontmostApplication else { return }
    switchedTo = WindowInfo.switches(at: point, front: front.processIdentifier, windows: WindowInfo.visible(own: true))
  }

  // MARK: Finding controls by name

  private var frontIsPrivate: Bool {
    guard preferences.video.hidesPrivateWindows, let front = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return false }
    return WindowInfo.visible().first { $0.process == front && $0.layer == 0 }.map { WindowInfo.isPrivate($0.title) } ?? false
  }
  private func controls() async -> [Control] {
    guard !frontIsPrivate, let display, let app = NSWorkspace.shared.frontmostApplication else { return [] }
    let isOwn = app.processIdentifier == ProcessInfo.processInfo.processIdentifier
    guard !isOwn || practice() != nil, !preferences.hiddenApps.contains(app.bundleIdentifier ?? "")
    else { return [] }
    let (process, area) = (app.processIdentifier, display.bounds)
    let icons = statusItems.current(in: area)
    return await Task.detached(priority: .userInitiated) { ControlReader.visible(process: process, in: area, window: isOwn ? "Practice" : nil) }.value + icons
  }
  /// Waits a moment for the control, since the step before may have just opened its window or menu.
  private func find(_ name: String) async throws -> Control {
    let end = ContinuousClock.now + .seconds(2)
    var last: [Control] = []
    repeat {
      last = await controls()
      if let found = try ControlReader.find(name, in: last) { return found }
      try await Task.sleep(for: .milliseconds(80))
    } while ContinuousClock.now < end
    let more = last.filter { $0.kind == "scroll area" }.map(\.note)
    let hint = more.contains { $0.contains("more below") } ? " There is more below, so it may be further down: scroll down 400." : more.isEmpty ? "" : " There is more above."
    if let app = AppFinder.named(name) { throw Problem("“\(name)” is not on screen. It is an app: open \(app.name)") }
    throw Problem("There is nothing called “\(name)” on screen.\(hint.isEmpty ? " Use a name from CONTROLS, or a position." : hint)")
  }
  /// Swaps names for positions, read from the app just before the step.
  private func located(_ action: Action, _ space: PictureSpace) async throws -> Action {
    func middle(_ control: Control) -> Spot { space.spot(CGPoint(x: control.frame.midX, y: control.frame.midY)) }
    switch action {
    case .move(let spot, let speed):
      guard let name = spot.name else { return action }
      return .move(middle(try await find(name)), speed: speed)
    case .click(let button, let spot?, let count):
      guard let name = spot.name else { return action }
      return .click(button, at: middle(try await find(name)), count: count)
    case .drag(var start, var end):
      if let name = start.name { start = middle(try await find(name)) }
      if let name = end.name { end = middle(try await find(name)) }
      return .drag(start, to: end)
    case .confirm(let time, let spot):
      guard let name = spot.name else { return action }
      return .confirm(milliseconds: time, at: middle(try await find(name)))
    case .draw(var mark, let canvas):
      guard let name = mark.points.first?.name else { return action }
      let frame = try await find(name).frame
      switch mark.kind {
      case .circle where frame.width < frame.height * 2:
        mark.points = [space.spot(CGPoint(x: frame.midX, y: frame.midY))]
        let radius = max(16, hypot(frame.width, frame.height) / 2 + 4)
        mark.radius = radius / space.length(1)
      case .label:
        // Under the control, or above it near the bottom of the screen.
        let below = frame.maxY + 60 < space.display.maxY
        let x = min(frame.minX, space.display.maxX - 20 - Double(mark.text.count) * 10)
        mark.points = [space.spot(CGPoint(x: max(space.display.minX + 4, x), y: below ? frame.maxY + 10 : frame.minY - 44))]
      default:
        let around = frame.insetBy(dx: -5, dy: mark.kind == .circle ? -2 : -5).intersection(space.display)
        // A circle around something wide would cover its neighbours, so it becomes a pill.
        if mark.kind == .circle {
          mark.kind = .box
          mark.corner = around.height / 2 / space.length(1)
        }
        mark.points = [space.spot(around.origin), space.spot(CGPoint(x: around.maxX - 1, y: around.maxY - 1))]
      }
      return .draw(mark, canvas: canvas)
    default: return action
    }
  }

  /// An earlier step of the same reply can move things, such as a new row that pushes a button down.
  /// A position on something from CONTROLS means that thing, wherever it is now.
  private func followed(_ action: Action, _ asked: Action, _ space: PictureSpace) async throws -> Action {
    guard hasActed, !listed.isEmpty, asked.usesPicture, case .click(let button, let spot?, let count) = action else { return action }
    let point = try space.point(spot, from: .zero)
    let moved = ControlReader.shift(of: point, from: listed, to: await controls())
    guard hypot(moved.dx, moved.dy) > 4 else { return action }
    return .click(button, at: space.spot(CGPoint(x: point.x + moved.dx, y: point.y + moved.dy)), count: count)
  }

  func letGo() async {
    await desktop.release()
    if let display { surfaces.rest(display) }
    // Give the pointer back, unless the user has already taken it.
    if let start = pointerStart, preferences.returnsPointer, watch.lastMoved() < pointerStart!.time {
      CGWarpMouseCursorPosition(start.at)
    }
    pointerStart = nil
    pointer.hide()
    if let awake { ProcessInfo.processInfo.endActivity(awake) }
    awake = nil
    settle(false)
  }

  /// The board to draw on, with how positions and lengths land on it.
  private func surface(_ canvas: String?, _ space: PictureSpace) throws
    -> (OverlayModel, (Spot, CGPoint?) throws -> CGPoint, (Double) -> Double)
  {
    var area = space
    let model: OverlayModel
    if let canvas {
      model = try surfaces.canvas(canvas)
      area.display = CGRect(origin: .zero, size: Surfaces.canvasSize)
    } else {
      guard let display else { throw Problem("No display is being watched.") }
      model = surfaces.overlay(display)
      area.display = CGRect(origin: .zero, size: space.display.size)
    }
    return (model, { spot, last in try area.point(spot, from: last ?? .zero) }, { area.length($0) })
  }

  /// Waits for the user to finish what they're doing, then takes focus out of OpenDive's own field.
  private func makeRoom(for action: Action) async throws {
    while true {
      let wait = isComposing() && action.scope != .passive ? 0.1 : watch.wait(for: action.scope)
      if wait <= 0 { break }
      try await Task.sleep(for: .seconds(wait))
    }
    guard action.scope == .keyboard, let key = NSApp.keyWindow, ownWindows().contains(key) else { return }
    (key as? ComposerPanel)?.giveUpFocus()
    try await Task.sleep(for: .milliseconds(60))
  }
  /// Lets a click pass through OpenDive's own windows to what's underneath.
  private func through(_ point: CGPoint, _ click: () async throws -> Void) async throws {
    let flipped = Surfaces.flipped(CGRect(origin: point, size: .zero)).origin
    let covering = preferences.video.showsOpenDive ? [] : ownWindows().filter { $0.isVisible && $0.frame.insetBy(dx: -4, dy: -4).contains(flipped) && !$0.ignoresMouseEvents }
    for window in covering { window.ignoresMouseEvents = true }
    defer { for window in covering { window.ignoresMouseEvents = false } }
    if !covering.isEmpty { try await Task.sleep(for: .milliseconds(40)) }
    try await click()
    if !covering.isEmpty { try await Task.sleep(for: .milliseconds(40)) }
  }

  // MARK: The pause before a click

  private func countdown(_ point: CGPoint, _ milliseconds: Double) async throws {
    guard let display else { return }
    let model = surfaces.overlay(display)
    skipPause = false
    let local = CGPoint(x: point.x - display.bounds.minX, y: point.y - display.bounds.minY)
    model.pending = PendingClick(at: local, text: "Clicking here", began: ProcessInfo.processInfo.systemUptime, duration: milliseconds / 1000)
    defer { model.pending = nil }
    let end = ContinuousClock.now + .milliseconds(milliseconds)
    while ContinuousClock.now < end, !skipPause {
      try await Task.sleep(for: .milliseconds(20))
      if model.pending == nil { throw Problem("The click was cancelled.") }
    }
  }
  private func skipPending() -> Bool {
    guard let display, surfaces.overlay(display).pending != nil else { return false }
    skipPause = true
    return true
  }

  // MARK: Safety

  private func check(_ action: Action, _ look: Look) async throws {
    guard preferences.safety != .off else { return }
    var point: CGPoint?
    switch action {
    case .click(_, let spot, _):
      let pointer = await desktop.pointer
      point = try spot.map { try look.space.point($0, from: pointer) } ?? pointer
    case .confirm(_, let spot): point = try look.space.point(spot, from: .zero)
    case .text, .press: break
    default: return
    }
    let target = point
    let found = await Task.detached { RiskRules.target(at: target) }.value
    guard var reason = RiskRules.reason(action, target: found) else { return }
    let step = Session.describe(action)
    Log.shared.add(.safety, "Checking \(step): \(reason)")
    if preferences.safety == .review {
      isChecking = true
      defer { isChecking = false }
      do {
        guard let blocked = try await review(step, reason, look) else {
          Log.shared.add(.safety, "Allowed \(step)")
          return
        }
        reason = blocked
      } catch is CancellationError { throw CancellationError() } catch {
        reason = "The check could not run. \(error.localizedDescription)"
      }
    }
    isChecking = false
    let allowed = await withTaskCancellationHandler {
      await withCheckedContinuation { answer in
        self.answer = answer
        stopped = SafetyStop(step: step, reason: reason)
      }
    } onCancel: {
      Task { @MainActor in self.settle(false) }
    }
    try Task.checkCancellation()
    Log.shared.add(.safety, allowed ? "The user allowed \(step)" : "The user refused \(step)")
    guard allowed else { throw Problem("The person did not allow this step. Do not try it another way. Ask them with say.") }
  }
  func settle(_ allowed: Bool) {
    stopped = nil
    answer?.resume(returning: allowed)
    answer = nil
  }
  private func review(_ step: String, _ reason: String, _ look: Look) async throws -> String? {
    guard let connection = preferences.connections.first(where: { $0.id == preferences.reviewer }) ?? preferences.connection
    else { return "No model is set up to check steps." }
    let question = SafetyReview.question(request: request(), step: step, reason: reason)
    let pictures = look.frames.last.map { [$0.jpeg] } ?? []
    var reply = ""
    for try await event in try await connection.engine().reply(
      to: EngineRequest(system: SafetyReview.instructions, turns: [Turn(role: .user, text: question, pictures: pictures)]))
    { if case .text(let text) = event { reply += text } }
    return SafetyReview.verdict(reply)
  }
}

extension MainActor {
  /// Runs on the main actor from another thread and waits for the result.
  static func assumeIsolatedOrAsync<T: Sendable>(_ body: @MainActor () -> T) -> T {
    if Thread.isMainThread { return MainActor.assumeIsolated(body) }
    return DispatchQueue.main.sync { MainActor.assumeIsolated(body) }
  }
}
