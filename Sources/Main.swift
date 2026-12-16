import AppKit
import Combine
import SwiftUI

@main @MainActor final class OpenDive: NSObject, NSApplicationDelegate, NSMenuDelegate {
  static func main() {
    let delegate = OpenDive()
    NSApplication.shared.delegate = delegate
    withExtendedLifetime(delegate) { NSApplication.shared.run() }
  }

  private var model: AppModel!
  private var item: NSStatusItem!
  private var watching: AnyCancellable?

  func applicationDidFinishLaunching(_ notification: Notification) {
    // A second copy would fight over shortcuts, the pointer and the saved work.
    let others = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "").filter { $0 != .current }
    if let other = others.first {
      other.activate()
      return NSApp.terminate(nil)
    }
    let model = AppModel()
    self.model = model
    NSApp.setActivationPolicy(model.preferences.showsInDock ? .regular : .accessory)
    NSApp.mainMenu = mainMenu()
    item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    item.button?.setAccessibilityLabel("OpenDive")
    let menu = NSHostingMenu(rootView: StatusMenu(app: model))
    item.menu = menu
    watching = model.session.$state.sink { [weak self] state in
      self?.item.button?.image = Self.icon(busy: state == .working)
    }
    model.registerShortcuts()
    model.launch()
    #if DEVELOPMENT
      DevelopmentHook.start(model)
    #endif
  }
  func applicationShouldHandleReopen(_ app: NSApplication, hasVisibleWindows: Bool) -> Bool {
    model?.show()
    return false
  }
  func applicationShouldTerminate(_ app: NSApplication) -> NSApplication.TerminateReply {
    guard let model else { return .terminateNow }
    Task {
      await model.quit()
      app.reply(toApplicationShouldTerminate: true)
    }
    return .terminateLater
  }

  private static func icon(busy: Bool) -> NSImage {
    let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { rect in
      let path = BloomShape(swell: busy ? 0.6 : 0.1).path(in: rect.insetBy(dx: 1, dy: 1)).cgPath
      guard let context = NSGraphicsContext.current?.cgContext else { return false }
      context.addPath(path)
      if busy {
        context.fillPath()
      } else {
        context.setLineWidth(1.5)
        context.strokePath()
      }
      return true
    }
    image.isTemplate = true
    return image
  }
  /// Text fields need these for copy, paste and undo to have shortcuts.
  private func mainMenu() -> NSMenu {
    let main = NSMenu()
    func add(_ title: String, _ items: [(String, Selector, String)]) {
      let menu = NSMenu(title: title)
      for (name, action, key) in items { menu.addItem(withTitle: name, action: action, keyEquivalent: key) }
      let holder = NSMenuItem()
      holder.submenu = menu
      main.addItem(holder)
    }
    add("OpenDive", [
      ("Settings…", #selector(openSettings), ","), ("Hide OpenDive", #selector(NSApplication.hide(_:)), "h"),
      ("Quit OpenDive", #selector(NSApplication.terminate(_:)), "q"),
    ])
    add("Edit", [
      ("Undo", Selector(("undo:")), "z"), ("Redo", Selector(("redo:")), "Z"), ("Cut", #selector(NSText.cut(_:)), "x"),
      ("Copy", #selector(NSText.copy(_:)), "c"), ("Paste", #selector(NSText.paste(_:)), "v"),
      ("Select All", #selector(NSText.selectAll(_:)), "a"),
    ])
    add("Window", [("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"), ("Close", #selector(NSWindow.performClose(_:)), "w")])
    return main
  }
  @objc private func openSettings() { model.windows.showSettings(model) }
}

private struct StatusMenu: View {
  @ObservedObject var app: AppModel
  var body: some View {
    Button(app.isShown ? "Hide OpenDive" : "Show OpenDive") { app.toggle() }
    Button(app.voice.isOn ? "Stop Listening" : "Talk") { app.voice.isOn ? app.toggleVoice() : app.show(voice: true) }
    Button("Stop") { app.stop() }.disabled(app.session.state == .idle)
    Divider()
    AppMenu(app: app, session: app.session)
  }
}
