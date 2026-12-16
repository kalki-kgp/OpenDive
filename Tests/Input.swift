import AppKit
import Foundation

/// Records events instead of posting them, so the tests never move the real pointer.
final class FakeEvents: EventSink, @unchecked Sendable {
  var events: [CGEvent] = []
  var pointer = CGPoint(x: 100, y: 100)
  func post(_ event: CGEvent) {
    events.append(event)
    switch event.type {
    case .keyDown, .keyUp, .flagsChanged, .scrollWheel: break
    default: pointer = event.location
    }
  }
  var types: [CGEventType] { events.map(\.type) }
  var keys: [(Int64, Bool)] {
    events.filter { [.keyDown, .keyUp, .flagsChanged].contains($0.type) }.map {
      ($0.getIntegerValueField(.keyboardEventKeycode), $0.type != .keyUp)
    }
  }
}

func testInput() async throws {
  // Positions
  let display = CGRect(x: 1512, y: -200, width: 1920, height: 1080)
  let space = PictureSpace(display: display, picture: CGSize(width: 1280, height: 720), coordinates: .thousand)
  expectEqual(try space.point(Spot(x: 500, y: 500), from: .zero), CGPoint(x: 2472, y: 340), "centre of a second display")
  var pixels = space
  pixels.coordinates = .pixels
  expectEqual(try pixels.point(Spot(x: 640, y: 360), from: .zero), CGPoint(x: 2472, y: 340), "same place in pixels")
  expectEqual(pixels.spot(CGPoint(x: 2472, y: 340)), Spot(x: 640, y: 360), "and back")
  expectEqual(try space.point(Spot(x: 1000, y: 1000), from: .zero), CGPoint(x: 3431, y: 879), "the far corner stays on the display")
  expectProblem("outside the picture") { _ = try space.point(Spot(x: 1200, y: 5), from: .zero) }
  let nudged = try space.point(Spot(x: -9000, y: 0, relativeX: true, relativeY: true), from: CGPoint(x: 1600, y: 0))
  expectEqual(nudged, CGPoint(x: 1512, y: 0), "a relative move stops at the edge")

  // Keyboard layout
  let layout = await KeyLayout.current()
  expect(layout.strokes["a"] != nil && layout.strokes["A"]?.shift == true, "layout has letters")

  func desktop() async -> (Desktop, FakeEvents) {
    let events = FakeEvents()
    let desktop = Desktop(sink: events)
    await desktop.configure(Desktop.Settings(pace: .fast, pressMilliseconds: 0, textMilliseconds: 0), layout: layout)
    return (desktop, events)
  }

  // Clicking
  var (mac, events) = await desktop()
  try await mac.click(.left, at: CGPoint(x: 300, y: 200), count: 2)
  expectEqual(events.types, [.mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDown, .leftMouseUp], "double-click")
  expectEqual(events.events.last?.getIntegerValueField(.mouseEventClickState), 2, "second click counts as two")
  expectEqual(events.pointer, CGPoint(x: 300, y: 200), "pointer is on target")
  expect(events.events.allSatisfy { $0.getIntegerValueField(.eventSourceUserData) == OwnInput.mark }, "own events are marked")

  (mac, events) = await desktop()
  try await mac.click(.left, at: CGPoint(x: 10, y: 10), count: 1)
  try await mac.click(.left, at: CGPoint(x: 10, y: 10), count: 1)
  expectEqual(events.events.last?.getIntegerValueField(.mouseEventClickState), 2, "two quick clicks make a double-click")
  try await mac.click(.left, at: CGPoint(x: 90, y: 10), count: 1)
  expectEqual(events.events.last?.getIntegerValueField(.mouseEventClickState), 1, "but not in two places")

  // Dragging
  (mac, events) = await desktop()
  try await mac.hold(.left)
  try await mac.move(to: CGPoint(x: 200, y: 100), speed: 2_000)
  expect(events.types.filter { $0 == .leftMouseDragged }.count > 3, "a drag has points along the way")
  expectEqual(await mac.held, ["left button"], "button is held")
  await mac.release()
  expectEqual(events.types.last, .leftMouseUp, "release lifts the button")
  expectEqual(await mac.held, [], "nothing is held")

  // Keys
  (mac, events) = await desktop()
  try await mac.press(Chord(modifiers: [.cmd, .shift], key: "s"))
  expectEqual(events.events.first { $0.getIntegerValueField(.keyboardEventKeycode) == Int64(layout.strokes["s"]!.code) }?
    .flags.intersection([.maskCommand, .maskShift]), [.maskCommand, .maskShift], "shortcut has its modifiers")
  expectEqual(events.events.count, 6, "every key goes down and up")
  expect(events.events.last?.flags.intersection([.maskCommand, .maskShift]).isEmpty == true, "modifiers are let go")
  (mac, events) = await desktop()
  try await mac.hold(Chord(modifiers: [.shift]))
  do {
    try await mac.type("x")
    expect(false, "typing while shift is held")
  } catch { expect(error is Problem, "typing needs free keys") }
  await mac.release()
  try await mac.type("Hé\n")
  let typed = events.events.filter { $0.type == .keyDown }.suffix(3).map { event in
    var count = 0
    var units = [UniChar](repeating: 0, count: 4)
    event.keyboardGetUnicodeString(maxStringLength: 4, actualStringLength: &count, unicodeString: &units)
    return String(utf16CodeUnits: units, count: count)
  }
  expectEqual(Array(typed.prefix(2)), ["H", "é"], "typed text")
  expectEqual(events.keys.last?.0, 36, "a line break presses return")

  // Stopping in the middle always lets go
  (mac, events) = await desktop()
  await mac.configure(Desktop.Settings(pace: .fast, pressMilliseconds: 5_000, textMilliseconds: 0), layout: layout)
  let stopped = mac
  let work = Task { try await stopped.click(.left, at: nil, count: 1) }
  try await Task.sleep(for: .milliseconds(40))
  work.cancel()
  _ = await work.result
  expectEqual(events.types.last, .leftMouseUp, "a cancelled click lifts the button")

  // Staying out of the user's way
  let quiet = QuietPeriods(pointer: 500, keyboard: 1000, click: 700)
  var user = UserActivity()
  expectEqual(user.wait(for: .button, at: 10, quiet), 0, "nobody is using the Mac")
  user.note(.keyboard, at: 10)
  expectEqual(user.wait(for: .button, at: 10.25, quiet), 0.75, "typing holds back clicks")
  expectEqual(user.wait(for: .pointer, at: 10.25, quiet), 0, "but not moving")
  expectEqual(user.wait(for: .drawing, at: 10, quiet), 0, "drawing never waits")
  user.buttonsDown = 1
  expect(user.wait(for: .keyboard, at: 99, quiet) > 0, "nothing runs during the user's drag")

  // Finding apps
  let apps = ["Search", "Safari", "Visual Studio Code", "Google Chrome", "System Settings", "Canvas", "Notes", "Notion"]
    .map { AppFinder.Found(name: $0, url: URL(filePath: "/x/\($0).app")) }
  for (spoken, want) in [("my Search browser", "Search"), ("safari", "Safari"), ("vs code", "Visual Studio Code"),
    ("Chrome", "Google Chrome"), ("settings", "System Settings"), ("the canvas app", "Canvas")]
  { expectEqual(try AppFinder.match(spoken, in: apps).name, want, "finds \(spoken)") }
  expectProblem("two apps") { _ = try AppFinder.match("not", in: apps) }
  expectProblem("no app") { _ = try AppFinder.match("Photoshop", in: apps) }
  expect(AppFinder.installed().contains { $0.name == "Safari" }, "Safari is found where macOS keeps it")
}
