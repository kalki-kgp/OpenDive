import AppKit
import SwiftUI

/// The Dock icon turns while OpenDive works, when it's shown in the Dock.
@MainActor final class DockIcon {
  private var timer: Timer?
  private var view: NSHostingView<DockFlower>?

  func show(_ state: Session.State) {
    guard state == .working else {
      guard timer != nil else { return }
      timer?.invalidate()
      (timer, view) = (nil, nil)
      NSApp.dockTile.contentView = nil
      NSApp.dockTile.display()
      return
    }
    guard timer == nil else { return }
    let view = NSHostingView(rootView: DockFlower(angle: 0))
    self.view = view
    NSApp.dockTile.contentView = view
    let began = Date.now
    let timer = Timer(timeInterval: 1 / 15, repeats: true) { _ in
      MainActor.assumeIsolated {
        view.rootView = DockFlower(angle: Date.now.timeIntervalSince(began) * 50)
        NSApp.dockTile.display()
      }
    }
    RunLoop.main.add(timer, forMode: .common)
    self.timer = timer
  }
}
private struct DockFlower: View {
  let angle: Double
  var body: some View {
    ZStack {
      if let icon = NSImage(named: "AppIcon") { Image(nsImage: icon).resizable() }
      Circle().trim(from: 0, to: 0.3).stroke(.white.opacity(0.9), style: StrokeStyle(lineWidth: 4, lineCap: .round))
        .rotationEffect(.degrees(angle)).padding(20)
    }.frame(width: 128, height: 128)
  }
}
