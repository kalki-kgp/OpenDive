import AppKit
import SwiftUI

extension Color {
  init(_ tint: Tint) { self.init(.sRGB, red: tint.red, green: tint.green, blue: tint.blue, opacity: tint.alpha) }
}

/// Draws a board. Strokes and writing appear over time, as if by hand.
struct BoardView: View {
  let board: Board
  var still = false
  /// On a display, panels are windows of their own, so they can be dragged and closed.
  var drawsPanels = true
  private var ends: Double {
    max(
      board.strokes.map { $0.began + $0.duration }.max() ?? 0,
      board.writing.map { $0.began + Double($0.text.count) * Board.secondsPerLetter }.max() ?? 0)
  }
  var body: some View {
    let moving = !still && ends > ProcessInfo.processInfo.systemUptime
    TimelineView(.animation(minimumInterval: 1 / 60, paused: !moving)) { _ in
      let now = still ? .infinity : ProcessInfo.processInfo.systemUptime
      ZStack(alignment: .topLeading) {
        // Glass panels are views, not paint, so they sit under the canvas.
        if drawsPanels { ForEach(board.marks.filter { $0.mark.kind == .platter }) { PlatterView(placed: $0).offset(x: $0.points[0].x, y: $0.points[0].y) } }
        Canvas { context, _ in
          context.addFilter(.shadow(color: .black.opacity(0.35), radius: 2))
          for placed in board.marks where placed.mark.kind != .platter && board.shows(placed.owner) { Self.draw(placed, in: &context) }
          for stroke in board.strokes where board.shows(stroke.owner) { Self.draw(stroke, at: now, in: &context) }
          for item in board.writing where board.shows(item.owner) { Self.draw(item, at: now, in: &context) }
          if board.selection.count > 2 {
            var path = Path()
            path.addLines(board.selection)
            path.closeSubpath()
            context.stroke(path, with: .color(.white), style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
          }
        }
      }
    }
  }

  private static func draw(_ p: Board.Placed, in context: inout GraphicsContext) {
    let mark = p.mark
    let color = Color(mark.stroke ?? mark.color ?? Tint("cyan")!)
    guard let first = p.points.first else { return }
    var path = Path()
    switch mark.kind {
    case .box, .rect, .fill:
      let rect = CGRect(x: first.x, y: first.y, width: p.points[1].x - first.x, height: p.points[1].y - first.y)
      path = mark.kind == .box ? Path(roundedRect: rect, cornerRadius: p.corner) : Path(rect)
      if mark.kind == .fill { context.fill(path, with: .color(Color(mark.fill ?? mark.color ?? Tint("cyan")!).opacity(0.3))) }
    case .line, .polyline: path.addLines(p.points)
    case .circle:
      path.addEllipse(in: CGRect(x: first.x - p.radius, y: first.y - p.radius, width: p.radius * 2, height: p.radius * 2))
    case .arc:
      path.addArc(
        center: first, radius: p.radius, startAngle: .degrees(mark.start), endAngle: .degrees(mark.end),
        clockwise: mark.end < mark.start)
    case .label:
      let weight: Font.Weight = mark.emphasized ? .semibold : .regular
      let font = mark.font.map { Font.custom($0, size: p.fontSize).weight(weight) } ?? .system(size: p.fontSize, weight: weight)
      let text = context.resolve(Text(mark.text).font(font).foregroundStyle(Color(mark.color ?? Tint("white")!)))
      let size = text.measure(in: CGSize(width: 420, height: 600))
      let box = CGRect(x: first.x, y: first.y, width: size.width + 20, height: size.height + 12)
      context.fill(Path(roundedRect: box, cornerRadius: 9), with: .color(mark.fill.map { Color($0) } ?? .black.opacity(0.78)))
      context.draw(text, in: box.insetBy(dx: 10, dy: 6))
      return
    case .platter: return
    }
    if let fill = mark.fill, mark.kind != .fill { context.fill(path, with: .color(Color(fill).opacity(0.4))) }
    context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: p.width, lineCap: .round, lineJoin: .round))
  }
  private static func draw(_ stroke: Board.Stroke, at now: Double, in context: inout GraphicsContext) {
    let done = stroke.duration > 0 ? min(1, max(0, (now - stroke.began) / stroke.duration)) : 1
    var path = Path()
    if stroke.points.count == 1 {
      let p = stroke.points[0]
      path.addEllipse(in: CGRect(x: p.x - stroke.width / 2, y: p.y - stroke.width / 2, width: stroke.width, height: stroke.width))
      context.fill(path, with: .color(Color(stroke.tint)))
      return
    }
    path.addLines(stroke.points)
    context.stroke(
      path.trimmedPath(from: 0, to: done), with: .color(Color(stroke.tint)),
      style: StrokeStyle(lineWidth: stroke.width, lineCap: .round, lineJoin: .round))
  }
  private static func draw(_ item: Board.Writing, at now: Double, in context: inout GraphicsContext) {
    let letters = now.isFinite ? Int((now - item.began) / Board.secondsPerLetter) : item.text.count
    guard letters > 0 else { return }
    let font = Font.system(size: item.size, weight: .medium, design: .rounded)
    let full = context.resolve(Text(item.text).font(font)).measure(in: CGSize(width: 600, height: 800))
    let box = CGRect(origin: item.at, size: full).insetBy(dx: -10, dy: -6)
    if let background = item.background {
      context.fill(Path(roundedRect: box, cornerRadius: 10), with: .color(Color(background).opacity(0.75)))
    }
    let text = Text(item.text.prefix(letters)).font(font).foregroundStyle(Color(item.tint))
    context.draw(context.resolve(text), in: CGRect(origin: item.at, size: full))
  }
}

/// A glass panel with optional text.
private struct PlatterView: View {
  let placed: Board.Placed
  var close: (() -> Void)?
  @State private var isHovered = false
  var body: some View {
    let (a, b) = (placed.points[0], placed.points[1])
    let shape = RoundedRectangle(cornerRadius: placed.corner, style: .continuous)
    Text(placed.mark.text)
      .font(.system(size: placed.fontSize, weight: placed.mark.emphasized ? .semibold : .regular))
      .minimumScaleFactor(0.5).padding(14)
      .frame(width: b.x - a.x, height: b.y - a.y, alignment: .topLeading)
      .glassEffect(placed.mark.color.map { .regular.tint(Color($0).opacity(0.5)) } ?? .regular, in: shape)
      .overlay(alignment: .topTrailing) {
        if let close, isHovered { RoundButton("xmark", "Close", size: 22, action: close).padding(8).transition(.opacity) }
      }
      .onHover { inside in withAnimation(.easeOut(duration: 0.12)) { isHovered = inside } }
  }
}

/// The pause before a click: where it will land and how long is left.
struct PendingClick: Equatable {
  var at: CGPoint
  var text: String
  var began: Double
  var duration: Double
}

@MainActor final class OverlayModel: ObservableObject {
  @Published var board = Board()
  @Published var pending: PendingClick?
  /// The latest step, when Settings asks for steps to be shown.
  @Published var step = ""
}

private struct OverlayView: View {
  @ObservedObject var model: OverlayModel
  var body: some View {
    ZStack(alignment: .topLeading) {
      BoardView(board: model.board, drawsPanels: false)
      if let pending = model.pending { PendingClickView(pending: pending) }
      if !model.step.isEmpty {
        Text(model.step).font(.title3.monospaced()).lineLimit(1).padding(.horizontal, 18).padding(.vertical, 10)
          .glassEffect(.regular, in: Capsule()).padding(.bottom, 90)
          .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
      }
    }.ignoresSafeArea()
  }
}
private struct PendingClickView: View {
  let pending: PendingClick
  var body: some View {
    TimelineView(.animation) { _ in
      let left = max(0, 1 - (ProcessInfo.processInfo.systemUptime - pending.began) / pending.duration)
      ZStack(alignment: .topLeading) {
        Circle().trim(from: 0, to: left).stroke(.white, style: StrokeStyle(lineWidth: 4, lineCap: .round))
          .rotationEffect(.degrees(-90)).frame(width: 44, height: 44)
          .background(Circle().stroke(.black.opacity(0.35), lineWidth: 6))
          .offset(x: pending.at.x - 22, y: pending.at.y - 22)
        HStack(spacing: 8) {
          Text(pending.text).lineLimit(1)
          Text("tab").font(.caption.weight(.semibold)).padding(.horizontal, 6).padding(.vertical, 2)
            .background(.white.opacity(0.2), in: RoundedRectangle(cornerRadius: 5))
          Text("to go now").foregroundStyle(.secondary)
        }
        .font(.callout).padding(.horizontal, 14).padding(.vertical, 8).glassEffect(.regular, in: Capsule())
        .fixedSize().offset(x: pending.at.x + 30, y: pending.at.y - 18)
      }
    }
  }
}

/// One clear window over each display, plus the named canvas windows.
@MainActor final class Surfaces: NSObject, NSWindowDelegate {
  private var overlays: [CGDirectDisplayID: (panel: NSPanel, model: OverlayModel, close: NSPanel)] = [:]
  /// Glass panels, by display and name.
  private var platters: [String: (panel: NSPanel, display: CGDirectDisplayID, id: String)] = [:]
  private var follower: Timer?
  private var frames: [UInt32: CGRect] = [:]
  private var canvases: [String: (window: NSWindow, model: OverlayModel, title: String)] = [:]
  static let canvasSize = CGSize(width: 800, height: 560)

  func overlay(_ display: DisplayInfo) -> OverlayModel {
    if let found = overlays[display.id] { return found.model }
    let frame = Self.flipped(display.bounds)
    let model = OverlayModel()
    let panel = Self.panel(frame)
    panel.ignoresMouseEvents = true
    panel.contentView = NSHostingView(rootView: OverlayView(model: model))
    panel.orderFrontRegardless()
    let close = Self.panel(CGRect(x: frame.maxX - 150, y: frame.minY + 24, width: 130, height: 40))
    close.contentView = NSHostingView(
      rootView: Button("Clear drawings") { [weak self, weak model] in
        model?.board.clear()
        self?.refresh()
      }.buttonStyle(.glass))
    overlays[display.id] = (panel, model, close)
    return model
  }
  /// Takes away what belongs to a step in progress. Drawings stay.
  func rest(_ display: DisplayInfo) {
    guard let model = overlays[display.id]?.model else { return }
    (model.pending, model.step) = (nil, "")
  }
  /// Call after anything drawn on a display has changed.
  func refresh() {
    let windows = Self.windowsInOrder()
    for (id, item) in overlays {
      let bounds = CGDisplayBounds(id)
      item.model.board.attach { point in
        // Nothing to follow in the menu bar.
        guard point.y > 40 else { return nil }
        return windows.first { $0.frame.contains(CGPoint(x: point.x + bounds.minX, y: point.y + bounds.minY)) }?.id
      }
      if item.model.board.isEmpty { item.close.orderOut(nil) } else { item.close.orderFrontRegardless() }
    }
    syncPlatters()
    follow(windows)
    let owned = overlays.values.contains { !$0.model.board.owners.isEmpty }
    if owned, follower == nil {
      let timer = Timer(timeInterval: 1 / 20, repeats: true) { [weak self] _ in
        MainActor.assumeIsolated { self?.follow(Self.windowsInOrder()) }
      }
      RunLoop.main.add(timer, forMode: .common)
      follower = timer
    } else if !owned {
      follower?.invalidate()
      (follower, frames) = (nil, [:])
    }
  }

  /// Other apps' ordinary windows, front to back.
  private static func windowsInOrder() -> [(id: UInt32, frame: CGRect)] {
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[CFString: Any]] ?? []
    return list.compactMap { window in
      guard window[kCGWindowLayer] as? Int == 0, (window[kCGWindowOwnerPID] as? pid_t) != ProcessInfo.processInfo.processIdentifier,
        (window[kCGWindowAlpha] as? Double ?? 1) > 0.05, let id = window[kCGWindowNumber] as? UInt32,
        let bounds = window[kCGWindowBounds] as? NSDictionary, let frame = CGRect(dictionaryRepresentation: bounds)
      else { return nil }
      return (id, frame)
    }
  }
  /// Moves drawings along with the windows they're on, and hides them with it.
  private func follow(_ windows: [(id: UInt32, frame: CGRect)]) {
    var seen: [UInt32: CGRect] = [:]
    for (display, item) in overlays {
      let bounds = CGDisplayBounds(display)
      var board = item.model.board
      for id in board.owners.keys {
        guard let place = windows.firstIndex(where: { $0.id == id }) else {
          board.hidden.insert(id)
          seen[id] = frames[id]
          continue
        }
        let frame = windows[place].frame
        if let old = frames[id], old.origin != frame.origin {
          board.shift(id, by: CGVector(dx: frame.minX - old.minX, dy: frame.minY - old.minY))
        }
        seen[id] = frame
        // Another window in front of the drawing covers it too.
        let middle = board.owners[id].map { CGPoint(x: $0.x + bounds.minX, y: $0.y + bounds.minY) } ?? .zero
        if windows[..<place].contains(where: { $0.frame.contains(middle) }) { board.hidden.insert(id) } else { board.hidden.remove(id) }
      }
      if board != item.model.board {
        item.model.board = board
        syncPlatters()
      }
    }
    frames = seen
  }
  private func syncPlatters() {
    var wanted = Set<String>()
    for (display, item) in overlays {
      let bounds = CGDisplayBounds(display)
      for placed in item.model.board.marks where placed.mark.kind == .platter && item.model.board.shows(placed.owner) {
        let key = "\(display)/\(placed.id)"
        wanted.insert(key)
        let (a, b) = (placed.points[0], placed.points[1])
        let frame = Self.flipped(CGRect(x: a.x + bounds.minX, y: a.y + bounds.minY, width: b.x - a.x, height: b.y - a.y))
        let view = PlatterView(placed: placed) { [weak self] in
          try? item.model.board.erase(placed.id)
          self?.refresh()
        }
        if let old = platters[key]?.panel {
          (old.contentView as? NSHostingView<PlatterView>)?.rootView = view
          if old.frame != frame { old.setFrame(frame, display: true) }
          continue
        }
        let panel = Self.panel(frame)
        panel.isMovableByWindowBackground = true
        panel.contentView = NSHostingView(rootView: view)
        platters[key] = (panel, display, placed.id)
        panel.delegate = self
        panel.orderFrontRegardless()
      }
    }
    for key in platters.keys where !wanted.contains(key) { platters.removeValue(forKey: key)?.panel.close() }
  }
  func windowDidMove(_ notification: Notification) {
    guard let panel = notification.object as? NSPanel, NSEvent.pressedMouseButtons & 1 == 1,
      let found = platters.values.first(where: { $0.panel === panel }), let model = overlays[found.display]?.model
    else { return }
    let (top, bounds) = (Self.flipped(panel.frame), CGDisplayBounds(found.display))
    model.board.place(found.id, at: CGPoint(x: top.minX - bounds.minX, y: top.minY - bounds.minY))
  }
  /// The windows the model should see in its pictures.
  var drawingWindows: Set<CGWindowID> {
    Set((overlays.values.map { $0.panel as NSWindow } + platters.values.map { $0.panel as NSWindow } + canvases.values.map(\.window)).map { CGWindowID($0.windowNumber) })
  }
  func clearAll() {
    for item in overlays.values {
      item.model.board.clear()
      item.model.pending = nil
    }
    refresh()
  }
  var summary: String {
    var lines = overlays.values.flatMap { $0.model.board.names }.sorted()
    lines += canvases.keys.sorted().map { "canvas \($0) “\(canvases[$0]!.title)”: \(canvases[$0]!.model.board.names.count) drawings" }
    return lines.joined(separator: ", ")
  }

  func canvas(_ id: String) throws -> OverlayModel {
    guard let found = canvases[id] else { throw Problem("There is no canvas called \(id). Use canvas open \(id) first.") }
    return found.model
  }
  func perform(_ action: CanvasAction) throws -> String {
    switch action {
    case .list: return canvases.isEmpty ? "No canvases." : "Canvases: " + canvases.keys.sorted().joined(separator: ", ")
    case .close(let id):
      guard let found = canvases.removeValue(forKey: id) else { throw Problem("There is no canvas called \(id).") }
      found.window.delegate = nil
      found.window.close()
      return "Closed \(id)."
    case .open(let id, let title):
      if let found = canvases[id] {
        if let title { found.window.title = title }
        found.window.orderFrontRegardless()
        return "\(id) is open."
      }
      guard canvases.count < 32 else { throw Problem("32 canvases are open. Close one first.") }
      let model = OverlayModel()
      let window = NSWindow(
        contentRect: CGRect(origin: .zero, size: Self.canvasSize), styleMask: [.titled, .closable, .miniaturizable],
        backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      window.title = title ?? id
      window.backgroundColor = NSColor(red: 0.07, green: 0.08, blue: 0.11, alpha: 1)
      window.contentView = NSHostingView(rootView: CanvasView(model: model))
      window.delegate = self
      window.center()
      window.orderFrontRegardless()
      canvases[id] = (window, model, title ?? id)
      return "Opened canvas \(id). It is \(Int(Self.canvasSize.width)) by \(Int(Self.canvasSize.height)); positions still use the picture's units."
    }
  }
  func windowWillClose(_ notification: Notification) {
    if let id = canvases.first(where: { $0.value.window === notification.object as? NSWindow })?.key { canvases[id] = nil }
  }

  private static func panel(_ frame: CGRect) -> NSPanel {
    let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    panel.level = .statusBar
    panel.backgroundColor = .clear
    panel.isOpaque = false
    panel.hasShadow = false
    panel.isReleasedWhenClosed = false
    panel.hidesOnDeactivate = false
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    return panel
  }
  /// Global top-left coordinates to AppKit's bottom-left ones.
  static func flipped(_ rect: CGRect) -> CGRect {
    CGRect(x: rect.minX, y: CGDisplayBounds(CGMainDisplayID()).height - rect.maxY, width: rect.width, height: rect.height)
  }
}

private struct CanvasView: View {
  @ObservedObject var model: OverlayModel
  var body: some View { BoardView(board: model.board).frame(width: Surfaces.canvasSize.width, height: Surfaces.canvasSize.height) }
}
