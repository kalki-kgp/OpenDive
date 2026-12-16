import AppKit
import CoreGraphics
import Foundation

/// Turns the model's positions into points on the display it was shown.
struct PictureSpace: Equatable, Codable, Sendable {
  /// The display in global points, origin at the top left of the main display.
  var display: CGRect
  /// The picture the model saw, in pixels.
  var picture: CGSize
  var coordinates: Connection.Coordinates

  private var units: CGSize { coordinates == .thousand ? CGSize(width: 1000, height: 1000) : picture }

  func point(_ spot: Spot, from pointer: CGPoint) throws -> CGPoint {
    func axis(_ value: Double, _ relative: Bool, _ units: Double, _ length: Double, _ origin: Double, _ now: Double) throws
      -> Double
    {
      if relative { return min(max(now + value / units * length, origin), origin + length - 1) }
      guard value >= 0, value <= units else {
        throw Problem("\(Int(value)) is outside the picture, which goes from 0 to \(Int(units)).")
      }
      return min(origin + value / units * length, origin + length - 1)
    }
    return CGPoint(
      x: try axis(spot.x, spot.relativeX, units.width, display.width, display.minX, pointer.x),
      y: try axis(spot.y, spot.relativeY, units.height, display.height, display.minY, pointer.y))
  }
  /// A length such as a radius or line width, in display points.
  func length(_ value: Double) -> Double { value / units.width * display.width }
  /// Where a display point falls in the model's units.
  func spot(_ point: CGPoint) -> Spot {
    Spot(
      x: ((point.x - display.minX) / display.width * units.width).rounded(),
      y: ((point.y - display.minY) / display.height * units.height).rounded())
  }
}

enum PointerPace: String, Codable, CaseIterable {
  case deliberate, balanced, fast
  /// Longer trips take longer, but not in proportion, the way a hand moves.
  func duration(_ distance: Double) -> Double {
    guard distance > 1 else { return 0 }
    switch self {
    case .fast: return 0
    case .balanced: return min(0.45, 0.06 * log2(1 + distance / 12))
    case .deliberate: return min(1.1, 0.14 * log2(1 + distance / 12))
    }
  }
}

/// Every event OpenDive makes carries this number, so it can tell its own input from the user's.
enum OwnInput { static let mark: Int64 = 0x4F44_4956 }

protocol EventSink: Sendable {
  func post(_ event: CGEvent)
  var pointer: CGPoint { get }
}
struct SystemEvents: EventSink {
  func post(_ event: CGEvent) { event.post(tap: .cghidEventTap) }
  var pointer: CGPoint { CGEvent(source: nil)?.location ?? .zero }
}

/// Moves the pointer, clicks, scrolls and types. Keeps track of everything held down so it can
/// always let go.
actor Desktop {
  struct Settings: Equatable, Codable {
    var pace = PointerPace.balanced
    /// Time between pressing and releasing a key or button.
    var pressMilliseconds = 35.0
    /// Pause after each typed character. Some apps drop text that arrives faster.
    var textMilliseconds = 1.0
    var keepBelowMenuBar = false
  }
  private let sink: EventSink
  private let source = CGEventSource(stateID: .privateState)
  var settings = Settings()
  private var layout = KeyLayout()
  private var heldKeys: [(name: String, code: UInt16, flag: CGEventFlags?)] = []
  private var heldButtons: [(button: MouseButton, clicks: Int64)] = []
  private var lastClick: (button: MouseButton, at: CGPoint, time: ContinuousClock.Instant, count: Int)?

  init(sink: EventSink = SystemEvents()) { self.sink = sink }
  func configure(_ settings: Settings, layout: KeyLayout) {
    self.settings = settings
    self.layout = layout
  }
  var pointer: CGPoint { sink.pointer }
  var held: [String] { heldKeys.map(\.name) + heldButtons.map { "\($0.button.rawValue) button" } }
  private var flags: CGEventFlags { heldKeys.reduce(into: []) { if let flag = $1.flag { $0.insert(flag) } } }

  private func send(_ event: CGEvent?, flags extra: CGEventFlags = []) throws {
    guard let event else { throw Problem("macOS could not create that input.") }
    event.setIntegerValueField(.eventSourceUserData, value: OwnInput.mark)
    event.flags = flags.union(extra)
    sink.post(event)
  }
  private func pause(_ milliseconds: Double) async throws {
    if milliseconds > 0 { try await Task.sleep(for: .milliseconds(milliseconds)) }
  }

  // MARK: Pointer

  func move(to target: CGPoint, speed: Double? = nil) async throws {
    let start = sink.pointer
    let distance = hypot(target.x - start.x, target.y - start.y)
    let seconds = speed.map { distance / max(1, $0) } ?? settings.pace.duration(distance)
    let frames = Int(min(60, seconds) * 120)
    let began = ContinuousClock.now
    if frames > 1 {
      for i in 1..<frames {
        let t = Double(i) / Double(frames)
        // Dragging needs an even pace: apps read the path. Plain moves ease in and out.
        let eased = heldButtons.isEmpty ? t * t * (3 - 2 * t) : t
        try place(CGPoint(x: start.x + (target.x - start.x) * eased, y: start.y + (target.y - start.y) * eased), from: start)
        try await Task.sleep(until: began + .seconds(seconds * t), clock: .continuous)
      }
    }
    try place(target, from: start)
  }
  private func place(_ point: CGPoint, from start: CGPoint) throws {
    let type: CGEventType
    let button: CGMouseButton
    switch heldButtons.last?.button {
    case nil: (type, button) = (.mouseMoved, .left)
    case .left: (type, button) = (.leftMouseDragged, .left)
    case .right: (type, button) = (.rightMouseDragged, .right)
    case .middle: (type, button) = (.otherMouseDragged, .center)
    }
    let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button)
    let now = sink.pointer
    event?.setIntegerValueField(.mouseEventDeltaX, value: Int64((point.x - now.x).rounded()))
    event?.setIntegerValueField(.mouseEventDeltaY, value: Int64((point.y - now.y).rounded()))
    if let held = heldButtons.last { event?.setIntegerValueField(.mouseEventClickState, value: held.clicks) }
    try send(event)
  }

  func click(_ button: MouseButton, at target: CGPoint?, count: Int) async throws {
    guard !heldButtons.contains(where: { $0.button == button }) else {
      throw Problem("The \(button.rawValue) button is already held. Use release first.")
    }
    if let target, target != sink.pointer {
      try await move(to: target)
      try await pause(12)
    }
    let point = target ?? sink.pointer
    // Two separate click commands close together are a double-click to macOS too.
    var first = 1
    if let last = lastClick, last.button == button, hypot(last.at.x - point.x, last.at.y - point.y) < 4,
      ContinuousClock.now - last.time < .seconds(NSEvent.doubleClickInterval), count == 1
    {
      first = last.count + 1
    }
    for n in 0..<max(1, count) {
      try press(button, at: point, clicks: Int64(first + n))
      do { try await pause(settings.pressMilliseconds) } catch {
        try? lift(button, at: point)
        throw error
      }
      try lift(button, at: point)
      if n + 1 < count { try await pause(30) }
    }
    lastClick = (button, point, .now, first + max(1, count) - 1)
  }
  func hold(_ button: MouseButton) throws {
    guard !heldButtons.contains(where: { $0.button == button }) else {
      throw Problem("The \(button.rawValue) button is already held.")
    }
    try press(button, at: sink.pointer, clicks: 1)
  }
  func letGo(_ button: MouseButton) throws { try lift(button, at: sink.pointer) }
  private func press(_ button: MouseButton, at point: CGPoint, clicks: Int64) throws {
    let event = mouse(button, down: true, at: point, clicks: clicks)
    try send(event)
    heldButtons.append((button, clicks))
  }
  private func lift(_ button: MouseButton, at point: CGPoint) throws {
    guard let i = heldButtons.firstIndex(where: { $0.button == button }) else { return }
    let clicks = heldButtons.remove(at: i).clicks
    try send(mouse(button, down: false, at: point, clicks: clicks))
  }
  private func mouse(_ button: MouseButton, down: Bool, at point: CGPoint, clicks: Int64) -> CGEvent? {
    let type: CGEventType
    let which: CGMouseButton
    switch button {
    case .left: (type, which) = (down ? .leftMouseDown : .leftMouseUp, .left)
    case .right: (type, which) = (down ? .rightMouseDown : .rightMouseUp, .right)
    case .middle: (type, which) = (down ? .otherMouseDown : .otherMouseUp, .center)
    }
    let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: which)
    event?.setIntegerValueField(.mouseEventClickState, value: clicks)
    return event
  }

  /// Scrolls in small steps, because many apps ignore one large jump.
  func scroll(dy: Double, dx: Double) async throws {
    var left = (y: max(-20_000, min(20_000, dy)), x: max(-20_000, min(20_000, dx)))
    while abs(left.y) >= 1 || abs(left.x) >= 1 {
      let y = max(-120, min(120, left.y))
      let x = max(-120, min(120, left.x))
      try send(
        CGEvent(
          scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: Int32(y), wheel2: Int32(x), wheel3: 0))
      left = (left.y - y, left.x - x)
      try await pause(8)
    }
  }

  // MARK: Keyboard

  func press(_ chord: Chord) async throws {
    let key = try chord.key.isEmpty ? nil : layout.code(for: chord.key)
    let modifiers = Chord.Modifier.allCases.filter { m in
      chord.modifiers.contains(m) && !heldKeys.contains { $0.flag == m.flag }
    }
    var extra = CGEventFlags()
    for m in modifiers {
      extra.insert(m.flag)
      try send(CGEvent(keyboardEventSource: source, virtualKey: m.code, keyDown: true), flags: extra)
    }
    func letGo() throws {
      for m in modifiers.reversed() {
        extra.remove(m.flag)
        try send(CGEvent(keyboardEventSource: source, virtualKey: m.code, keyDown: false), flags: extra)
      }
    }
    do {
      if let key {
        var all = extra
        if key.shift { all.insert(.maskShift) }
        if key.option { all.insert(.maskAlternate) }
        try await tap(key.code, all)
      } else {
        try await pause(settings.pressMilliseconds)
      }
    } catch {
      try? letGo()
      throw error
    }
    try letGo()
  }
  private func tap(_ code: UInt16, _ flags: CGEventFlags) async throws {
    // Arrow and function keys carry these flags on a real keyboard, and some apps check.
    var all = flags
    if (123...126).contains(code) { all.formUnion([.maskNumericPad, .maskSecondaryFn]) }
    try send(CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true), flags: all)
    let wait: Void? = try? await pause(settings.pressMilliseconds)
    try send(CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false), flags: all)
    if wait == nil { throw CancellationError() }
  }
  func press(_ hotkey: SystemHotkey) async throws {
    guard held.isEmpty else { throw Problem("Use release before a system shortcut.") }
    let keys = try hotkey.assigned()
    try await tap(keys.code, keys.flags)
  }
  func hold(_ chord: Chord) throws {
    for m in Chord.Modifier.allCases where chord.modifiers.contains(m) && !heldKeys.contains(where: { $0.flag == m.flag }) {
      heldKeys.append((m.rawValue, m.code, m.flag))
      try send(CGEvent(keyboardEventSource: source, virtualKey: m.code, keyDown: true))
    }
    if !chord.key.isEmpty {
      guard !heldKeys.contains(where: { $0.name == chord.key }) else { throw Problem("\(chord.key) is already held.") }
      let key = try layout.code(for: chord.key)
      heldKeys.append((chord.key, key.code, nil))
      try send(CGEvent(keyboardEventSource: source, virtualKey: key.code, keyDown: true))
    }
  }

  func type(_ text: String) async throws {
    guard heldKeys.isEmpty else { throw Problem("Use release before typing. Held: \(held.joined(separator: ", ")).") }
    for c in text {
      try Task.checkCancellation()
      if c.isNewline {
        try await tap(36, [])
      } else if c == "\t" {
        try await tap(48, [])
      } else {
        let units = Array(String(c).utf16)
        // The real key where the layout has one: terminals and games read the key, not the text.
        let stroke = c == " " ? KeyLayout.Stroke(code: 49) : layout.strokes[c]
        for down in [true, false] {
          let event = CGEvent(keyboardEventSource: source, virtualKey: stroke?.code ?? 0, keyDown: down)
          event?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
          try send(event, flags: stroke?.shift == true ? .maskShift : [])
        }
      }
      try await pause(settings.textMilliseconds)
    }
  }

  /// Lets go of every key and button. Safe to call at any time, as often as needed.
  func release() {
    let point = sink.pointer
    for held in heldButtons.reversed() { try? lift(held.button, at: point) }
    heldButtons = []
    while let key = heldKeys.popLast() {
      try? send(CGEvent(keyboardEventSource: source, virtualKey: key.code, keyDown: false))
    }
  }
}
