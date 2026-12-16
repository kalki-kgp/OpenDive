import AppKit

/// A window on screen, as macOS lists them from front to back.
struct WindowInfo: Equatable {
  var id: UInt32
  var process: pid_t
  var app: String
  /// 0 for ordinary windows. Menus, the Dock and the menu bar are above that.
  var layer: Int
  var frame: CGRect
  var title = ""

  /// How browsers mark a private window in its title.
  static func isPrivate(_ title: String) -> Bool {
    let title = title.lowercased()
    return ["(incognito)", "[inprivate]", "- inprivate", "(inprivate)", "(private browsing)", "— private browsing", "- private browsing", "- brave (private)", "(private)"]
      .contains(where: title.hasSuffix) || title.hasPrefix("private browsing")
  }
  /// Every window of an app that has a private one open, and whether it is private. Empty when none is.
  static func privacy(_ windows: [WindowInfo]) -> [UInt32: Bool] {
    let owners = Set(windows.filter { isPrivate($0.title) }.map(\.process))
    return Dictionary(windows.filter { owners.contains($0.process) }.map { ($0.id, isPrivate($0.title)) }) { $0 || $1 }
  }

  /// Other apps' windows, front to back. OpenDive's ordinary windows can be added, but never the
  /// clear ones it draws on, which cover the whole screen.
  static func visible(own: Bool = false) -> [WindowInfo] {
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[CFString: Any]] ?? []
    return list.compactMap { window in
      guard let process = window[kCGWindowOwnerPID] as? pid_t, process != ProcessInfo.processInfo.processIdentifier || own && window[kCGWindowLayer] as? Int == 0,
        (window[kCGWindowAlpha] as? Double ?? 1) > 0.05, let id = window[kCGWindowNumber] as? UInt32,
        let bounds = window[kCGWindowBounds] as? NSDictionary, let frame = CGRect(dictionaryRepresentation: bounds)
      else { return nil }
      return WindowInfo(
        id: id, process: process, app: window[kCGWindowOwnerName] as? String ?? "another app", layer: window[kCGWindowLayer] as? Int ?? 0, frame: frame,
        title: window[kCGWindowName] as? String ?? "")
    }
  }

  /// The menus that are open, in any app including this one.
  static func openMenus() -> Set<UInt32> {
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[CFString: Any]] ?? []
    return Set(list.filter { $0[kCGWindowLayer] as? Int == NSWindow.Level.popUpMenu.rawValue }.compactMap { $0[kCGWindowNumber] as? UInt32 })
  }

  /// The app a click at this point would bring forward, or nil when the app in front stays there.
  static func switches(at point: CGPoint, front: pid_t, windows: [WindowInfo]) -> String? {
    // These two have windows as large as the screen, or under the pointer, that clicks go through.
    let hit = windows.first { $0.frame.contains(point) && !["Dock", "Window Server"].contains($0.app) }
    guard let hit, hit.process != front, hit.layer == 0 else { return nil }
    return hit.app
  }
}
