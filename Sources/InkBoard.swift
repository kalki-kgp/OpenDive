import CoreGraphics
import Foundation

/// Drawings on one display or in one canvas window. Positions are points in that surface.
struct Board: Equatable {
  /// What a drawing was made on. It moves along with that window, and hides when the window does.
  enum Owner: Equatable {
    case undecided, screen
    case window(UInt32)
  }
  struct Placed: Equatable, Identifiable {
    var id: String
    var mark: Mark
    var points: [CGPoint]
    var radius: Double
    var width: Double
    var corner: Double
    var fontSize: Double
    var owner = Owner.undecided
  }
  struct Stroke: Equatable, Identifiable {
    var id: Int
    var points: [CGPoint]
    var tint: Tint
    var width: Double
    /// When drawing started and how long it takes, for showing it being drawn.
    var began: Double
    var duration: Double
    var owner = Owner.undecided
  }
  struct Writing: Equatable, Identifiable {
    var id: Int
    var text: String
    var at: CGPoint
    var tint: Tint
    var size: Double
    var background: Tint?
    var began: Double
    var owner = Owner.undecided
  }
  /// What each tool remembers between commands.
  struct Tool: Equatable {
    var tint: Tint
    var size: Double
    var speed = 1400.0
    var at: CGPoint?
    var down: Int?
  }

  private(set) var marks: [Placed] = []
  private(set) var strokes: [Stroke] = []
  private(set) var writing: [Writing] = []
  private(set) var selection: [CGPoint] = []
  /// Windows that can't be seen right now. What's drawn on them isn't shown either.
  var hidden: Set<UInt32> = []
  private var tools: [InkTool: Tool] = [:]
  private var background: Tint? = Tint("black")
  private var clipboard: [Stroke] = []
  private var next = 1
  static let limit = 400

  var isEmpty: Bool { marks.isEmpty && strokes.isEmpty && writing.isEmpty }
  var names: [String] { marks.map(\.id) }

  mutating func clear() {
    let kept = clipboard
    self = Board()
    clipboard = kept
  }

  // MARK: Windows underneath

  func shows(_ owner: Owner) -> Bool { if case .window(let id) = owner { !hidden.contains(id) } else { true } }
  /// Decides what each new drawing belongs to, from its middle.
  mutating func attach(_ find: (CGPoint) -> UInt32?) {
    func owner(_ points: [CGPoint]) -> Owner {
      let box = Self.bounds(points)
      return find(CGPoint(x: box.midX, y: box.midY)).map(Owner.window) ?? .screen
    }
    for i in marks.indices where marks[i].owner == .undecided { marks[i].owner = owner(marks[i].points) }
    for i in strokes.indices where strokes[i].owner == .undecided { strokes[i].owner = owner(strokes[i].points) }
    for i in writing.indices where writing[i].owner == .undecided { writing[i].owner = owner([writing[i].at]) }
  }
  /// The middle of everything drawn on each window.
  var owners: [UInt32: CGPoint] {
    var boxes: [UInt32: CGRect] = [:]
    let all = marks.map { ($0.owner, $0.points) } + strokes.map { ($0.owner, $0.points) } + writing.map { ($0.owner, [$0.at]) }
    for (owner, points) in all {
      if case .window(let id) = owner { boxes[id] = (boxes[id] ?? .null).union(Self.bounds(points)) }
    }
    return boxes.mapValues { CGPoint(x: $0.midX, y: $0.midY) }
  }
  mutating func shift(_ window: UInt32, by move: CGVector) {
    func moved(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x + move.dx, y: p.y + move.dy) }
    for i in marks.indices where marks[i].owner == .window(window) { marks[i].points = marks[i].points.map(moved) }
    for i in strokes.indices where strokes[i].owner == .window(window) { strokes[i].points = strokes[i].points.map(moved) }
    for i in writing.indices where writing[i].owner == .window(window) { writing[i].at = moved(writing[i].at) }
  }
  /// Puts a panel where the user dragged it. From then on it stays there.
  mutating func place(_ id: String, at origin: CGPoint) {
    guard let i = marks.firstIndex(where: { $0.id == id }), let first = marks[i].points.first else { return }
    marks[i].points = marks[i].points.map { CGPoint(x: $0.x + origin.x - first.x, y: $0.y + origin.y - first.y) }
    marks[i].owner = .screen
  }

  // MARK: Shapes

  /// Adds a shape, or replaces the one with the same name. Returns its name.
  mutating func draw(_ mark: Mark, _ place: (Spot) throws -> CGPoint, _ length: (Double) -> Double) throws -> String {
    guard marks.count < Self.limit || mark.id.map(names.contains) == true else {
      throw Problem("There are already \(Self.limit) drawings. Use clear first.")
    }
    let id = mark.id ?? "\(mark.kind.rawValue)\(next)"
    next += 1
    let placed = Placed(
      id: id, mark: mark, points: try mark.points.map(place), radius: length(mark.radius),
      width: mark.width.map(length) ?? 4, corner: mark.corner.map(length) ?? (mark.kind == .platter ? 18 : 8),
      fontSize: mark.size.map(length) ?? mark.style.points)
    if let i = marks.firstIndex(where: { $0.id == id }) { marks[i] = placed } else { marks.append(placed) }
    return id
  }
  mutating func erase(_ id: String) throws {
    guard let i = marks.firstIndex(where: { $0.id == id }) else { throw Problem("There is no drawing called \(id).") }
    marks.remove(at: i)
  }

  // MARK: Ink

  /// Applies an ink command and returns how many seconds it takes to appear.
  mutating func apply(_ action: InkAction, now: Double, style: DrawingSettings = DrawingSettings(), _ place: (Spot, CGPoint?) throws -> CGPoint, _ length: (Double) -> Double) throws
    -> Double
  {
    switch action {
    case .move(let name, let spot):
      var tool = self.tool(name)
      tool.at = try place(spot, tool.at)
      tool.down = nil
      tools[name] = tool
      return 0
    case .lift(let name):
      tools[name]?.down = nil
      return 0
    case .stroke(let name, let spots, let tint, let size, let speed, let lift):
      var tool = self.tool(name)
      if let tint { tool.tint = tint }
      if let size { tool.size = length(size) }
      if let speed { tool.speed = length(speed) }
      var points: [CGPoint] = []
      if tool.down != nil, let at = tool.at { points.append(at) }
      for spot in spots { points.append(try place(spot, points.last ?? tool.at)) }
      tool.at = points.last
      let path = style.smooths ? Self.smooth(points) : points
      let seconds = min(4, Self.distance(path) / max(1, tool.speed * style.speed))
      if name == .eraser {
        erase(along: path, radius: tool.size / 2)
      } else {
        guard strokes.count < Self.limit else { throw Problem("There is too much ink. Use clear first.") }
        strokes.append(Stroke(id: next, points: path, tint: tool.tint, width: tool.size, began: now, duration: seconds))
        next += 1
      }
      tool.down = lift ? nil : 1
      tools[name] = tool
      return name == .eraser ? 0 : seconds
    case .write(let text, let spot, let tint, let size):
      writing.append(
        Writing(
          id: next, text: text, at: try place(spot, nil), tint: tint ?? Tint("white")!, size: size.map(length) ?? 22,
          background: background, began: now))
      next += 1
      return min(3, Double(text.count) * Self.secondsPerLetter)
    case .background(let tint):
      background = tint
      return 0
    case .select(let spots):
      var last: CGPoint?
      selection = try spots.map { spot in
        let point = try place(spot, last)
        last = point
        return point
      }
      guard !selected.isEmpty else {
        selection = []
        throw Problem("There is no ink inside that selection.")
      }
      return 0
    case .copySelection, .cutSelection:
      let chosen = selected
      guard !chosen.isEmpty else { throw Problem("Select ink before copying or cutting.") }
      clipboard = chosen
      if action == .cutSelection {
        strokes.removeAll { stroke in chosen.contains { $0.id == stroke.id } }
        selection = []
      }
      return 0
    case .paste(let spot):
      guard !clipboard.isEmpty else { throw Problem("Copy or cut ink before pasting.") }
      let box = Self.bounds(clipboard.flatMap(\.points))
      let target = try spot.map { try place($0, nil) } ?? CGPoint(x: box.minX + 24, y: box.minY + 24)
      for var stroke in clipboard {
        stroke.points = stroke.points.map { CGPoint(x: $0.x - box.minX + target.x, y: $0.y - box.minY + target.y) }
        (stroke.id, stroke.began, stroke.duration, stroke.owner) = (next, now, 0, .undecided)
        next += 1
        strokes.append(stroke)
      }
      return 0
    }
  }
  static let secondsPerLetter = 0.03

  private func tool(_ name: InkTool) -> Tool {
    let tints = ["cyan", "pink", "yellow", "green", "orange", "purple", "white"]
    let index = InkTool.allCases.firstIndex(of: name) ?? 0
    return tools[name]
      ?? Tool(tint: Tint(tints[index % tints.count])!, size: name == .eraser ? 28 : 4)
  }
  private var selected: [Stroke] {
    guard selection.count >= 3 else { return [] }
    let path = CGMutablePath()
    path.addLines(between: selection)
    path.closeSubpath()
    return strokes.filter { stroke in
      stroke.points.filter { path.contains($0) }.count * 2 > stroke.points.count
    }
  }
  /// Rubs out the parts of strokes the eraser passes over, which can split one stroke into several.
  private mutating func erase(along path: [CGPoint], radius: Double) {
    let rub = Self.dense(path, every: max(2, radius / 2))
    var left: [Stroke] = []
    for stroke in strokes {
      let reach = radius + stroke.width / 2
      var piece: [CGPoint] = []
      var pieces: [[CGPoint]] = []
      var touched = false
      for point in Self.dense(stroke.points, every: 4) {
        if rub.contains(where: { hypot($0.x - point.x, $0.y - point.y) <= reach }) {
          touched = true
          if piece.count > 1 { pieces.append(piece) }
          piece = []
        } else {
          piece.append(point)
        }
      }
      if !touched {
        left.append(stroke)
        continue
      }
      if piece.count > 1 { pieces.append(piece) }
      for points in pieces {
        left.append(Stroke(id: next, points: points, tint: stroke.tint, width: stroke.width, began: 0, duration: 0, owner: stroke.owner))
        next += 1
      }
    }
    strokes = left
  }

  // MARK: Geometry

  static func bounds(_ points: [CGPoint]) -> CGRect {
    points.reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: .zero)) }
  }
  static func distance(_ points: [CGPoint]) -> Double {
    zip(points, points.dropFirst()).reduce(0) { $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y) }
  }
  static func dense(_ points: [CGPoint], every step: Double) -> [CGPoint] {
    guard var last = points.first else { return [] }
    var out = [last]
    for point in points.dropFirst() {
      let count = max(1, Int(hypot(point.x - last.x, point.y - last.y) / step))
      for i in 1...count {
        let t = Double(i) / Double(count)
        out.append(CGPoint(x: last.x + (point.x - last.x) * t, y: last.y + (point.y - last.y) * t))
      }
      last = point
    }
    return out
  }
  /// A curve through every point, so a few points from the model look like a hand-drawn line.
  static func smooth(_ p: [CGPoint]) -> [CGPoint] {
    guard p.count > 2 else { return p }
    var out = [p[0]]
    for i in 0..<(p.count - 1) {
      let (a, b, c, d) = (p[max(0, i - 1)], p[i], p[i + 1], p[min(p.count - 1, i + 2)])
      let steps = max(2, min(24, Int(hypot(c.x - b.x, c.y - b.y) / 6)))
      for s in 1...steps {
        let t = Double(s) / Double(steps)
        func at(_ a: Double, _ b: Double, _ c: Double, _ d: Double) -> Double {
          0.5 * (2 * b + (c - a) * t + (2 * a - 5 * b + 4 * c - d) * t * t + (3 * b - a - 3 * c + d) * t * t * t)
        }
        out.append(CGPoint(x: at(a.x, b.x, c.x, d.x), y: at(a.y, b.y, c.y, d.y)))
      }
    }
    return out
  }
}
