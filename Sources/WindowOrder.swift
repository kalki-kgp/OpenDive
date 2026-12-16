import AppKit

/// A window on screen, as macOS lists them from front to back.
struct WindowInfo: Equatable {
  var id: UInt32
  var process: pid_t
  var app: String
  /// 0 for ordinary windows. Menus, the Dock and the menu bar are above that.
  var layer: Int
  var frame: CGRect

  /// Other apps' windows, front to back.
  static func visible() -> [WindowInfo] {
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[CFString: Any]] ?? []
    return list.compactMap { window in
      guard let process = window[kCGWindowOwnerPID] as? pid_t, process != ProcessInfo.processInfo.processIdentifier,
        (window[kCGWindowAlpha] as? Double ?? 1) > 0.05, let id = window[kCGWindowNumber] as? UInt32,
        let bounds = window[kCGWindowBounds] as? NSDictionary, let frame = CGRect(dictionaryRepresentation: bounds)
      else { return nil }
      return WindowInfo(
        id: id, process: process, app: window[kCGWindowOwnerName] as? String ?? "another app", layer: window[kCGWindowLayer] as? Int ?? 0, frame: frame)
    }
  }

  /// The app a click at this point would bring forward, or nil when the app in front stays there.
  static func switches(at point: CGPoint, front: pid_t, windows: [WindowInfo]) -> String? {
    // These two have windows as large as the screen, or under the pointer, that clicks go through.
    let hit = windows.first { $0.frame.contains(point) && !["Dock", "Window Server"].contains($0.app) }
    guard let hit, hit.process != front, hit.layer == 0 else { return nil }
    return hit.app
  }
}
