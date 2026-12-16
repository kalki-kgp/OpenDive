import AppKit
import SwiftUI

@MainActor private final class PointerModel: ObservableObject {
  struct Ring: Identifiable {
    var id: Int
    var began: Double
  }
  @Published var style = PointerStyle.black
  @Published var rings: [Ring] = []
  @Published var angle = 0.0
}

/// Draws OpenDive's own pointer over the real one while it works, so it's clear who is moving it.
@MainActor final class AgentPointer {
  private let model = PointerModel()
  private var panel: NSPanel?
  private var link: Timer?
  private var flight: (from: CGPoint, began: Double)?
  private var hidden = false
  private var nextRing = 1
  private static let side = 120.0

  func show(_ style: PointerStyle, from start: CGPoint?) {
    guard style != .system else { return hide() }
    model.style = style
    if panel == nil { panel = makePanel() }
    if link == nil {
      if let start { flight = (start, ProcessInfo.processInfo.systemUptime) }
      setSystemPointer(hidden: style != .rings)
      let link = Timer(timeInterval: 1 / 120, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.follow() } }
      RunLoop.main.add(link, forMode: .common)
      self.link = link
      follow()
      panel?.orderFrontRegardless()
    }
  }
  func hide() {
    link?.invalidate()
    link = nil
    flight = nil
    model.angle = 0
    panel?.orderOut(nil)
    setSystemPointer(hidden: false)
  }
  /// Turns the arrow around its tip.
  func turn(_ degrees: Double) { withAnimation(.easeOut(duration: 0.15)) { model.angle = degrees } }
  func clicked() {
    guard link != nil else { return }
    let ring = PointerModel.Ring(id: nextRing, began: ProcessInfo.processInfo.systemUptime)
    nextRing += 1
    model.rings.append(ring)
    Task {
      try? await Task.sleep(for: .milliseconds(500))
      model.rings.removeAll { $0.id == ring.id }
    }
  }

  private func follow() {
    guard let panel else { return }
    var at = NSEvent.mouseLocation
    if let flight {
      // Fly out of the composer the first time, then stay on the pointer.
      let t = min(1, (ProcessInfo.processInfo.systemUptime - flight.began) / 0.38)
      let eased = 1 - pow(1 - t, 3)
      at = CGPoint(x: flight.from.x + (at.x - flight.from.x) * eased, y: flight.from.y + (at.y - flight.from.y) * eased)
      if t >= 1 { self.flight = nil }
    }
    panel.setFrameOrigin(CGPoint(x: at.x - Self.side / 2, y: at.y - Self.side / 2))
  }
  private func makePanel() -> NSPanel {
    let panel = NSPanel(
      contentRect: CGRect(x: 0, y: 0, width: Self.side, height: Self.side), styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered, defer: false)
    panel.level = .screenSaver
    (panel.backgroundColor, panel.isOpaque, panel.hasShadow) = (.clear, false, false)
    (panel.ignoresMouseEvents, panel.hidesOnDeactivate, panel.isReleasedWhenClosed) = (true, false, false)
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    panel.contentView = NSHostingView(rootView: PointerView(model: model))
    return panel
  }
  /// An app in the background may only hide the pointer after telling the window server so.
  private func setSystemPointer(hidden: Bool) {
    guard hidden != self.hidden else { return }
    self.hidden = hidden
    if hidden {
      typealias Main = @convention(c) () -> Int32
      typealias Set = @convention(c) (Int32, Int32, CFString, CFTypeRef) -> Int32
      let everywhere = UnsafeMutableRawPointer(bitPattern: -2)
      guard let main = dlsym(everywhere, "CGSMainConnectionID"), let set = dlsym(everywhere, "CGSSetConnectionProperty") else { return }
      let id = unsafeBitCast(main, to: Main.self)()
      _ = unsafeBitCast(set, to: Set.self)(id, id, "SetsCursorInBackground" as CFString, kCFBooleanTrue)
      CGDisplayHideCursor(CGMainDisplayID())
    } else {
      CGDisplayShowCursor(CGMainDisplayID())
    }
  }
}

private struct PointerView: View {
  @ObservedObject var model: PointerModel
  var body: some View {
    ZStack {
      ForEach(model.rings) { ring in
        TimelineView(.animation) { _ in
          let t = min(1, (ProcessInfo.processInfo.systemUptime - ring.began) / 0.45)
          Circle().stroke(Color(red: 0.2, green: 0.62, blue: 0.98).opacity(1 - t), lineWidth: 3 * (1 - t) + 0.5)
            .frame(width: 14 + 54 * t, height: 14 + 54 * t)
        }
      }
      switch model.style {
      case .system, .rings: EmptyView()
      case .black:
        // The tip sits at the middle of the view.
        ArrowShape().fill(.black).stroke(.white, style: StrokeStyle(lineWidth: 1.6, lineJoin: .round))
          .frame(width: 20, height: 21).offset(x: 9, y: 10).shadow(color: .black.opacity(0.35), radius: 2, y: 1)
      case .bloom:
        ZStack(alignment: .topLeading) {
          Bloom(size: 30).offset(x: 11, y: 11)
          ArrowShape().fill(.black).stroke(.white, style: StrokeStyle(lineWidth: 1.6, lineJoin: .round)).frame(width: 18, height: 19)
        }.offset(x: 20, y: 20)
      }
    }.frame(width: 120, height: 120).rotationEffect(.degrees(model.angle))
  }
}
