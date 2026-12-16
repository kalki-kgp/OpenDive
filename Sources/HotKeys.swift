import AppKit
import Carbon
import SwiftUI

extension KeyCombo {
  init?(_ event: NSEvent) {
    let flags = event.modifierFlags
    var modifiers = 0
    if flags.contains(.command) { modifiers |= cmdKey }
    if flags.contains(.option) { modifiers |= optionKey }
    if flags.contains(.control) { modifiers |= controlKey }
    if flags.contains(.shift) { modifiers |= shiftKey }
    let isFunctionKey = flags.contains(.function) && event.keyCode >= 96
    // A shortcut without a modifier would swallow ordinary typing.
    guard modifiers & ~shiftKey != 0 || isFunctionKey else { return nil }
    self.init(code: UInt32(event.keyCode), modifiers: UInt32(modifiers))
  }
  /// As macOS writes it, such as ⌃Space.
  @MainActor var text: String {
    let m = Int(modifiers)
    let marks = [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")].filter { m & $0.0 != 0 }.map(\.1)
    return marks.joined() + KeyLayout.current().label(for: CGKeyCode(code))
  }
}

/// Shortcuts that work in every app.
@MainActor final class HotKeys {
  private var keys: [UInt32: (ref: EventHotKeyRef, action: () -> Void)] = [:]
  private var handler: EventHandlerRef?
  private static let signature: OSType = 0x4F44_4B59

  /// Returns false when another app already uses the shortcut.
  @discardableResult
  func set(_ id: UInt32, _ combo: KeyCombo?, _ action: @escaping () -> Void) -> Bool {
    installHandler()
    if let old = keys.removeValue(forKey: id) { UnregisterEventHotKey(old.ref) }
    guard let combo else { return true }
    var ref: EventHotKeyRef?
    let status = RegisterEventHotKey(
      combo.code, combo.modifiers, EventHotKeyID(signature: Self.signature, id: id), GetApplicationEventTarget(), 0, &ref)
    guard status == noErr, let ref else { return false }
    keys[id] = (ref, action)
    return true
  }
  private func installHandler() {
    guard handler == nil else { return }
    var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
    InstallEventHandler(
      GetApplicationEventTarget(),
      { _, event, me in
        var id = EventHotKeyID()
        GetEventParameter(
          event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
          MemoryLayout<EventHotKeyID>.size, nil, &id)
        let number = id.id
        let keys = Unmanaged<HotKeys>.fromOpaque(me!).takeUnretainedValue()
        MainActor.assumeIsolated { keys.keys[number]?.action() }
        return noErr
      }, 1, &type, Unmanaged.passUnretained(self).toOpaque(), &handler)
  }
}

/// A button that records the next shortcut pressed.
struct ShortcutField: View {
  @Binding var combo: KeyCombo
  let standard: KeyCombo
  @State private var monitor: Any?
  private var recording: Bool { monitor != nil }

  var body: some View {
    HStack(spacing: 6) {
      Button(recording ? "Press a shortcut" : combo.text) { recording ? stop() : record() }
        .monospacedDigit().frame(minWidth: 130, alignment: .trailing)
      if combo != standard {
        Button("Use \(standard.text)", systemImage: "arrow.uturn.backward") { combo = standard }
          .labelStyle(.iconOnly).buttonStyle(.borderless).help("Use \(standard.text)")
      }
    }.onDisappear(perform: stop)
  }
  private func record() {
    monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
      if event.keyCode == UInt16(kVK_Escape) {
        stop()
      } else if let new = KeyCombo(event) {
        combo = new
        stop()
      } else {
        NSSound.beep()
      }
      return nil
    }
  }
  private func stop() {
    if let monitor { NSEvent.removeMonitor(monitor) }
    monitor = nil
  }
}
