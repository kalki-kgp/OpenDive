import AppKit
import Foundation
import SwiftUI

func testScreen() async throws {
  // Choosing frames
  func frame(_ id: Int, _ time: Double, _ level: UInt8) -> Frame {
    Frame(id: id, time: time, jpeg: Data(), size: .zero, signature: [UInt8](repeating: level, count: 100))
  }
  let still = (0..<10).map { frame($0, Double($0) * 0.3, 50) }
  expectEqual(Frame.story(still, count: 3, window: 3).map(\.id), [9], "a still screen sends one frame")
  let moving = (0..<10).map { frame($0, Double($0) * 0.3, UInt8($0 * 20)) }
  let story = Frame.story(moving, count: 3, window: 3)
  expectEqual(story.count, 3, "movement sends several")
  expect(story.map(\.time) == story.map(\.time).sorted() && story.last?.id == 9, "oldest first, newest last")
  expectEqual(Frame.story(moving, count: 5, window: 0.5).allSatisfy { $0.time > 2.1 }, true, "only recent frames")
  expectEqual(ScreenFeed.size(of: CGSize(width: 1470, height: 956), width: 1281), CGSize(width: 1280, height: 832), "even size")

  // Controls are listed in the model's own units
  let space = PictureSpace(display: CGRect(x: 0, y: 0, width: 1470, height: 956), picture: CGSize(width: 1280, height: 832), coordinates: .thousand)
  expectEqual(
    ControlReader.text([Control(kind: "button", name: "7", frame: CGRect(x: 294, y: 660, width: 50, height: 50), note: "")], space),
    "\"7\" button 217,717", "a control's middle")
  func control(_ name: String, _ x: Double = 0, _ note: String = "") -> Control {
    Control(kind: "button", name: name, frame: CGRect(x: x, y: 0, width: 20, height: 20), note: note)
  }
  let controls = [control("Save"), control("Save As…", 40), control("%", 80), control("Delete", 120, "disabled"), control("Edit", 160), control("Edit", 400)]
  expectEqual(try ControlReader.find("save", in: controls)?.name, "Save", "the exact name wins over a longer one")
  expectEqual(try ControlReader.find("save as", in: controls)?.name, "Save As…", "punctuation doesn't matter")
  expectEqual(try ControlReader.find("%", in: controls)?.name, "%", "a name that's only a sign")
  expectEqual(try ControlReader.find("Print", in: controls), nil, "not there")
  let field = Control(kind: "field", name: "Place", frame: CGRect(x: 200, y: 0, width: 20, height: 20))
  let menu = Control(kind: "menu", name: "Edit", frame: CGRect(x: 600, y: 0, width: 20, height: 20))
  expectEqual(try ControlReader.find("Place field", in: controls + [field]), field, "a name with its kind")
  expectEqual(try ControlReader.find("Edit menu", in: controls + [menu]), menu, "the kind tells two with one name apart")
  expectEqual(try ControlReader.find("Place option", in: controls + [field]), field, "the wrong kind still finds it")

  let row = Control(kind: "row", name: "Documents", frame: CGRect(x: 0, y: 0, width: 500, height: 20))
  expectEqual(ControlReader.at(CGPoint(x: 45, y: 5), in: [row] + controls)?.name, "Save As…", "the button, not the row it's in")
  expectEqual(ControlReader.at(CGPoint(x: 900, y: 5), in: controls), nil, "nothing there")

  // A step can push down what the next one clicks
  let pushed = controls.map { var moved = $0; moved.frame.origin.y += 40; return moved }
  expectEqual(ControlReader.shift(of: CGPoint(x: 45, y: 5), from: controls, to: pushed), CGVector(dx: 0, dy: 40), "it follows the control")
  expectEqual(ControlReader.shift(of: CGPoint(x: 165, y: 5), from: controls, to: pushed), .zero, "not when two have that name")
  expectEqual(ControlReader.shift(of: CGPoint(x: 300, y: 5), from: controls, to: pushed), .zero, "nothing was there")
  expectEqual(ControlReader.shift(of: CGPoint(x: 45, y: 5), from: controls, to: []), .zero, "it's gone")
  expectProblem("two with one name") { _ = try ControlReader.find("Edit", in: controls) }
  expectProblem("disabled") { _ = try ControlReader.find("Delete", in: controls) }

  // Drawing
  let place: (Spot) -> CGPoint = { CGPoint(x: $0.x, y: $0.y) }
  let inkPlace: (Spot, CGPoint?) -> CGPoint = { s, last in
    CGPoint(x: s.x + (s.relativeX ? last?.x ?? 0 : 0), y: s.y + (s.relativeY ? last?.y ?? 0 : 0))
  }
  var board = Board()
  func draw(_ line: String) throws {
    switch try ActionParser.parse(line) {
    case .draw(let mark, _): _ = try board.draw(mark, place, { $0 })
    case .ink(let ink): _ = try board.apply(ink, now: 0, inkPlace, { $0 })
    case .erase(let id, _): try board.erase(id)
    default: throw Problem("not a drawing")
    }
  }
  try draw("box 10,10,50,50 red id save")
  try draw("box 20,20,60,60 blue id save")
  expectEqual(board.marks.count, 1, "the same name replaces a drawing")
  try draw("erase save")
  expectProblem("erase twice") { try draw("erase save") }

  // Ink
  try draw("pen down 10,10 60,10")
  try draw("pen +0,+50")
  expectEqual(board.strokes.last?.points.last, CGPoint(x: 60, y: 60), "a lowered pen carries on")
  try draw("pen2 red 4 200,200 300,200")
  try draw("eraser 20 250,180 250,220")
  expectEqual(board.strokes.count, 4, "rubbing out the middle leaves two pieces")
  try draw("selection 190,190 310,190 310,210 190,210")
  try draw("selection cut")
  expectEqual(board.strokes.count, 2, "cut")
  try draw("selection paste 400,400")
  expectEqual(Board.bounds(board.strokes.suffix(2).flatMap(\.points)).minX, 400, "paste moves the ink")
  expectProblem("empty selection") { try draw("selection 0,900 5,900 5,905") }
  board.clear()
  expect(board.isEmpty, "clear")

  // A click on another app's window brings that app forward
  let (front, behind) = (CGRect(x: 100, y: 100, width: 200, height: 300), CGRect(x: 0, y: 0, width: 800, height: 600))
  let order = [
    WindowInfo(id: 1, process: 9, app: "Window Server", layer: 9999, frame: CGRect(x: 310, y: 210, width: 20, height: 20)),
    WindowInfo(id: 2, process: 8, app: "Dock", layer: 20, frame: CGRect(x: 0, y: 0, width: 1470, height: 956)),
    WindowInfo(id: 3, process: 1, app: "Calculator", layer: 101, frame: CGRect(x: 300, y: 400, width: 90, height: 90)),
    WindowInfo(id: 4, process: 1, app: "Calculator", layer: 0, frame: front),
    WindowInfo(id: 5, process: 2, app: "System Settings", layer: 0, frame: behind),
  ]
  expectEqual(WindowInfo.switches(at: CGPoint(x: 150, y: 150), front: 1, windows: order), nil, "inside the front app")
  expectEqual(WindowInfo.switches(at: CGPoint(x: 315, y: 215), front: 1, windows: order), "System Settings", "just beside it, under the pointer")
  expectEqual(WindowInfo.switches(at: CGPoint(x: 320, y: 420), front: 1, windows: order), nil, "its own menu, over the other app")
  expectEqual(WindowInfo.switches(at: CGPoint(x: 900, y: 700), front: 1, windows: order), nil, "no window at all")

  // The practice window knows when each job is done
  var practice = Practice()
  expectEqual(Practice.jobs.map { practice.isDone($0.id) }, [false, false, false, false], "nothing is done at first")
  (practice.place, practice.amount, practice.category) = ("Blue Bottle", "$24.50", "Food")
  expect(!practice.isDone(0), "an expense has to be saved")
  practice.isSaved = true
  practice.volume = 68.4
  practice.dentist = "Friday"
  practice.add("Milk")
  practice.add(" milk ")
  practice.add("eggs")
  practice.list[0].isTicked = true
  expectEqual(Practice.jobs.map { practice.isDone($0.id) }, [true, true, true, true], "all done")
  expectEqual(practice.list.count, 4, "nothing is listed twice")
  let links = "See https://example.com/a and file:///etc/hosts".withLinks.runs.compactMap(\.link?.absoluteString)
  expectEqual(links, ["https://example.com/a"], "only web addresses become links")

  // Private browser windows
  for title in ["News - Google Chrome (Incognito)", "Start — Private Browsing", "Bing - Microsoft Edge [InPrivate]", "Private Browsing"] {
    expect(WindowInfo.isPrivate(title), "\(title) is private")
  }
  expect(!WindowInfo.isPrivate("How private browsing works - Google Chrome"), "a page about it isn't")
  func browser(_ id: UInt32, _ process: pid_t, _ title: String) -> WindowInfo {
    WindowInfo(id: id, process: process, app: "Browser", layer: 0, frame: .zero, title: title)
  }
  expectEqual(WindowInfo.privacy([browser(1, 5, "News"), browser(2, 6, "Notes")]), [:], "nothing to hide")
  expectEqual(
    WindowInfo.privacy([browser(1, 5, "News"), browser(2, 6, "Notes"), browser(3, 5, "Bank (Incognito)")]), [1: false, 3: true],
    "only the private window is hidden, and the same app's other windows are kept")
  // Labels beside and above controls
  func box(_ kind: String, _ x: Double, _ y: Double, _ w: Double = 200, name: String = "") -> Control {
    Control(kind: kind, name: name, frame: CGRect(x: x, y: y, width: w, height: 20))
  }
  let words = [("Place", CGRect(x: 10, y: 100, width: 40, height: 16)), ("Amount", CGRect(x: 10, y: 140, width: 50, height: 16)), ("Notes", CGRect(x: 300, y: 178, width: 50, height: 16))]
  let filled = ControlReader.label([box("field", 120, 98), box("pop-up", 120, 138), box("text area", 300, 200), box("button", 120, 98), box("field", 120, 98, name: "Own name")], with: words)
  expectEqual(filled.map(\.name), ["Place", "Amount", "Notes", "", "Own name"], "names from the words beside or above")
  let slider = ControlReader.text([box("slider", 200, 100, 400, name: "Volume")], PictureSpace(display: CGRect(x: 0, y: 0, width: 1000, height: 1000), picture: CGSize(width: 1000, height: 1000), coordinates: .thousand))
  expectEqual(slider, "\"Volume\" slider 400,110 (lowest is at x 200, highest at x 600)", "a slider says where its ends are")
  // A field without a name
  let area = Control(kind: "text area", name: "", frame: CGRect(x: 0, y: 0, width: 50, height: 50))
  expectEqual(try ControlReader.find("text area", in: [area]), area, "the only text area")
  expectEqual(try ControlReader.find("text area", in: [area, area]), nil, "not when there are two")

  // Drawings stay with the window they were made on
  try draw("box 100,100,200,200 red id a")
  try draw("box 500,500,600,600 red id b")
  board.attach { $0.x < 300 ? 7 : nil }
  expectEqual(board.owners, [7: CGPoint(x: 150, y: 150)], "only one is on a window")
  board.shift(7, by: CGVector(dx: 10, dy: -20))
  expectEqual(board.marks.map(\.points[0]), [CGPoint(x: 110, y: 80), CGPoint(x: 500, y: 500)], "only that one moves")
  board.hidden = [7]
  expectEqual(board.marks.map { board.shows($0.owner) }, [false, true], "and hides with its window")
  board.clear()

  // Every kind of drawing renders
  for line in ["box 20,20,160,90 red", "fill 180,20,300,90 yellow", "circle 360,55,34 green", "arc 440,55,34,0,250 pink",
    "line 20,120,300,120 white width 6", "polyline 320,120 360,100 400,130 460,105 orange",
    "label 20,140 white style title2 bold : Click here", "platter 220,140,460,220 tint blue : A glass note",
    "pen cyan 5 20,250 80,210 140,260 200,215", "write 240,240 mint 20 : by hand"]
  { try draw(line) }
  let finished = board
  let image = await MainActor.run {
    let renderer = ImageRenderer(
      content: BoardView(board: finished, still: true).frame(width: 500, height: 300).background(Color(white: 0.25)))
    return renderer.nsImage?.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:))?.representation(using: .png, properties: [:])
  }
  expect((image?.count ?? 0) > 5_000, "drawings render")
  try image?.write(to: URL(filePath: ".build/drawings.png"))

  // The log
  let file = FileManager.default.temporaryDirectory.appending(path: "opendive-\(UUID().uuidString)/session.log")
  defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
  let log = Log(file: file)
  log.startRequest()
  log.add(.user, "first")
  log.startRequest()
  log.add(.user, "second")
  log.add(.action, "click 1,2")
  expect(!log.lastRequest().contains("first") && log.lastRequest().contains("click 1,2"), "copy only the last request")
  expect(try String(contentsOf: file, encoding: .utf8).contains("second"), "the file is written live")
  log.clear()
  expect(log.all().isEmpty, "clear the window")
  expect(try String(contentsOf: file, encoding: .utf8).contains("first"), "but not the file")
}
