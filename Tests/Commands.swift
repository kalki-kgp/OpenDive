import Foundation

func testCommands() async throws {
  func parse(_ line: String) throws -> Action { try ActionParser.parse(line) }

  // Pointer
  expectEqual(try parse("move 500,300"), .move(Spot(x: 500, y: 300), speed: nil), "move")
  expectEqual(
    try parse("move +10,-20 900"),
    .move(Spot(x: 10, y: -20, relativeX: true, relativeY: true), speed: 900), "relative move")
  expectEqual(try parse("click 10,20"), .click(.left, at: Spot(x: 10, y: 20), count: 1), "click")
  expectEqual(
    try parse("click right 10,20 double"), .click(.right, at: Spot(x: 10, y: 20), count: 2), "click words")
  expectEqual(try parse("tripleclick"), .click(.left, at: nil, count: 3), "click in place")
  for line in ["scroll 300", "scroll down 300", "scroll 300 down", "scroll down 300 pixels"] { expectEqual(try parse(line), .scroll(dy: -300, dx: 0), line) }
  expectEqual(try parse("scroll -300"), .scroll(dy: 300, dx: 0), "a negative number goes up")
  expectEqual(try parse("scroll up"), .scroll(dy: 400, dx: 0), "without an amount")
  expectEqual(try parse("scroll right 50"), .scroll(dy: 0, dx: -50), "sideways")
  expectProblem("scroll to the end") { _ = try parse("scroll end") }
  expectEqual(try parse("confirm 800 5,6"), .confirm(milliseconds: 800, at: Spot(x: 5, y: 6)), "confirm")
  expectEqual(try parse("confirm cancel"), .cancelConfirm, "confirm cancel")
  expectEqual(try parse("drag"), .holdButton(.left), "drag alone holds the button")
  expectEqual(try parse("drag right"), .holdButton(.right), "with another button")
  let drag = Action.drag(Spot(x: 1, y: 2), to: Spot(x: 30, y: 40))
  for line in ["drag 1,2 30,40", "drag 1,2 to 30,40", "drag 1,2 -> 30,40"] { expectEqual(try parse(line), drag, line) }
  expectEqual(
    try parse("drag \"Dentist 10:00\" to \"Friday\""), .drag(Spot(x: 0, y: 0, name: "Dentist 10:00"), to: Spot(x: 0, y: 0, name: "Friday")), "drag by name")
  expectEqual(
    try parse("drag \"Volume\" slider 747,631 780,631"), .drag(Spot(x: 0, y: 0, name: "Volume"), to: Spot(x: 780, y: 631)), "a line copied from the list")
  expectProblem("drag to one place") { _ = try parse("drag 1,2") }
  expectProblem("relative confirm") { _ = try parse("confirm 800 +5,6") }
  expectProblem("angle range") { _ = try parse("angle 400") }
  expectProblem("not a number") { _ = try parse("move nan,3") }
  expectProblem("release takes nothing") { _ = try parse("release shift") }

  // Keyboard
  expectEqual(try parse("press Cmd+Shift+S"), .press(Chord(modifiers: [.cmd, .shift], key: "s")), "chord")
  expectEqual(try parse("press cmd++"), .press(Chord(modifiers: [.cmd], key: "+")), "plus key")
  expectEqual(try parse("press esc"), .press(Chord(key: "escape")), "key alias")
  expectEqual(try parse("hold shift"), .hold(Chord(modifiers: [.shift])), "hold modifier")
  expectEqual(try parse("text a: b\\nc"), .text("a: b\nc"), "text keeps punctuation")
  expectEqual(try parse("hotkey mission_control"), .hotkey(.missionControl), "system shortcut")
  expectProblem("two keys") { _ = try parse("press a+b") }
  expectProblem("unknown key") { _ = try parse("press banana") }
  expect(Set(SystemHotkey.allCases.map(\.number)).count == SystemHotkey.allCases.count, "unique hot key numbers")

  // Drawing
  if case .draw(let mark, let canvas) = try parse("box 1,2,30,40 red width 3 id save on plan") {
    expectEqual(mark.points, [Spot(x: 1, y: 2), Spot(x: 30, y: 40)], "box corners")
    expectEqual(mark.color, Tint("red"), "box colour")
    expectEqual(mark.width, 3, "box width")
    expectEqual(mark.id, "save", "box id")
    expectEqual(canvas, "plan", "box canvas")
  } else { expect(false, "box") }
  if case .draw(let mark, _) = try parse("label 5,6 white style title2 font \"Avenir Next\" bold : Save: here") {
    expectEqual(mark.text, "Save: here", "label text keeps its colon")
    expectEqual(mark.font, "Avenir Next", "quoted font")
    expect(mark.emphasized && mark.style == .title2, "label style")
  } else { expect(false, "label") }
  for line in ["fill 0,0,5,5 #11223344", "rect 0,0,5,5", "line 0,0,5,5", "circle 5,5,3", "arc 5,5,3,0,90",
    "polyline 0,0 5,5 9,0", "platter 0,0,50,50 tint blue radius 8"]
  { _ = try parse(line) }
  expectEqual(Tint("#11223344")?.alpha, Double(0x44) / 255, "colour alpha")
  expectProblem("backwards box") { _ = try parse("box 30,40,1,2") }
  expectProblem("unknown colour") { _ = try parse("circle 5,5,3 blurple") }
  expectEqual(
    try parse("pen down red 4 @300 1,1 2,2"),
    .ink(.stroke(.pen, [Spot(x: 1, y: 1), Spot(x: 2, y: 2)], color: Tint("red"), size: 4, speed: 300, lift: false)), "pen")
  expectEqual(try parse("pen3 up"), .ink(.lift(.pen3)), "lift one pen")
  expectEqual(try parse("selection paste 4,5"), .ink(.paste(Spot(x: 4, y: 5))), "paste ink")
  expectEqual(try parse("bg off"), .ink(.background(nil)), "ink background")
  expectEqual(try parse("canvas open plan \"My plan\""), .canvas(.open("plan", title: "My plan")), "canvas")

  // Work
  expectEqual(try parse("task stop 3 paused"), .task(.stop(3, .paused)), "pause a task")
  expectEqual(try parse("task list queued"), .task(.list(.queued, text: nil)), "list tasks")
  expectEqual(try parse("files read notes.md 10 5"), .files(.read("notes.md", offset: 9, limit: 5)), "read lines")
  expectEqual(try parse("files search task1 -- red car"), .files(.search("task1", "red car")), "search files")
  expectEqual(
    try parse("history items role=user limit=5 -- invoice"),
    .history(.items(HistoryQuery(role: "user", text: "invoice", limit: 5))), "history")
  expectEqual(try parse("done Saved."), .done("Saved."), "done")
  expectProblem("prose") { _ = try parse("I will now click the button") }

  // Streaming
  var reader = ActionReader()
  expect(reader.feed("status Sav").isEmpty, "no action from half a line")
  expectEqual(reader.feed("ing\nclick 1,2\nte").count, 2, "lines run as they arrive")
  expectEqual(reader.feed("xt hi").count, 0, "last line waits")
  let last = reader.finish()
  expect(last.count == 1 && (try? last[0].get()) == .text("hi"), "last line runs at the end")

  var block = ActionReader()
  let written = block.feed("files write notes.md\nline 1\nclick 1,2\nEND\nclick 3,4\n")
  expectEqual(written.count, 2, "block is one action")
  expectEqual(try written[0].get(), .files(.write("notes.md", "line 1\nclick 1,2")), "block text is not run")
  var open = ActionReader()
  _ = open.feed("files write notes.md\nline 1\n")
  expect(open.finish().contains { if case .failure = $0 { true } else { false } }, "unfinished block is reported")

  var fenced = ActionReader()
  expectEqual(fenced.feed("```\n1. click 5,5\n- press return\n```\n").count, 2, "fences and bullets are ignored")

  // Controls by name
  expectEqual(try ActionParser.parse("click \"Save As…\""), .click(.left, at: Spot(x: 0, y: 0, name: "Save As…"), count: 1), "click a name")
  expectEqual(try ActionParser.parse("click right \"my notes.txt\" double"), .click(.right, at: Spot(x: 0, y: 0, name: "my notes.txt"), count: 2), "with a button and count")
  expectEqual(try ActionParser.parse("click “OK”"), .click(.left, at: Spot(x: 0, y: 0, name: "OK"), count: 1), "curly quotes")
  expectEqual(try ActionParser.parse("move \"File\""), .move(Spot(x: 0, y: 0, name: "File"), speed: nil), "point at a name")
  if case .draw(let mark, _) = try ActionParser.parse("label \"Clock\" red : The time") {
    expect(mark.points.first?.name == "Clock" && mark.text == "The time" && mark.color == Tint("red"), "label a name")
  } else { expect(false, "label a name") }
  expectEqual(try ActionParser.parse("click \"All Clear\" button 254,665"), .click(.left, at: Spot(x: 0, y: 0, name: "All Clear"), count: 1), "a whole line copied from the list")
  var live = ActionReader(typesLive: true)
  var typed: [String] = []
  for piece in ["text The quick brown ", "fox jumps over the la", "zy dog\\n", "and runs\npress return\n"] {
    for case .success(let action) in live.feed(piece) {
      switch action {
      case .text(let t), .moreText(let t): typed.append(t)
      case .press: typed.append("<return>")
      default: expect(false, "unexpected \(action)")
      }
    }
  }
  expect(typed.count > 2, "long text is typed while it's still being written")
  expectEqual(typed.joined(), "The quick brown fox jumps over the lazy dog\nand runs<return>", "with nothing lost or doubled")
  var whole = ActionReader()
  expectEqual(whole.feed("text The quick brown fox jumps over the lazy").count, 0, "and only when that's on")
  expectProblem("an empty name") { _ = try ActionParser.parse("click \"\"") }
}
