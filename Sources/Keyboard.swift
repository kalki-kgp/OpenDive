import Carbon
import CoreGraphics
import Foundation

/// Which physical key types which character on the keyboard layout in use. On an AZERTY layout
/// the "a" key is elsewhere, so fixed US positions would press the wrong shortcut.
struct KeyLayout: Equatable, Sendable {
  struct Stroke: Equatable, Sendable {
    var code: UInt16
    var shift = false
    var option = false
  }
  var strokes: [Character: Stroke] = [:]

  /// Must run on the main thread: the system's input source calls require it.
  @MainActor static func current() -> KeyLayout {
    let source =
      TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue()
      ?? TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue()
    guard let source, let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else {
      return KeyLayout()
    }
    let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
    var layout = KeyLayout()
    data.withUnsafeBytes { bytes in
      guard let table = bytes.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return }
      // Plain keys first, so "a" maps to the bare key and not to some option combination.
      for (shift, option) in [(false, false), (true, false), (false, true), (true, true)] {
        let modifiers = UInt32((shift ? shiftKey : 0) | (option ? optionKey : 0)) >> 8 & 0xFF
        for code in UInt16(0)..<128 where !keypad.contains(code) {
          var dead: UInt32 = 0
          var length = 0
          var units = [UniChar](repeating: 0, count: 4)
          let result = UCKeyTranslate(
            table, code, UInt16(kUCKeyActionDown), modifiers, UInt32(LMGetKbdType()),
            OptionBits(kUCKeyTranslateNoDeadKeysMask), &dead, 4, &length, &units)
          guard result == noErr, length > 0 else { continue }
          let text = String(utf16CodeUnits: units, count: length)
          guard text.count == 1, let c = text.first, !c.isWhitespace, c.unicodeScalars.first!.value > 32,
            c.unicodeScalars.first!.value != 127, layout.strokes[c] == nil
          else { continue }
          layout.strokes[c] = Stroke(code: code, shift: shift, option: option)
        }
      }
    }
    return layout
  }
  private static let keypad = Set<UInt16>([65, 67, 69, 71, 75, 76, 78, 81, 82, 83, 84, 85, 86, 87, 88, 89, 91, 92])

  /// The key as it's written on the keyboard, for showing a shortcut.
  func label(for code: UInt16) -> String {
    let signs = ["return": "↩", "tab": "⇥", "delete": "⌫", "escape": "⎋", "left": "←", "right": "→", "up": "↑", "down": "↓"]
    if let name = KeyNames.special.filter({ $0.value == code }).keys.sorted(by: { ($0.count, $0) > ($1.count, $1) }).first {
      return signs[name] ?? name.capitalized
    }
    let plain = strokes.first { $0.value == Stroke(code: code) }
    return plain.map { String($0.key).uppercased() } ?? "key \(code)"
  }

  func code(for name: String) throws -> Stroke {
    if let code = KeyNames.special[name] { return Stroke(code: code) }
    guard let c = name.first, name.count == 1, let stroke = strokes[c] else {
      throw Problem("The key “\(name)” isn't on this keyboard layout. Use text to type it.")
    }
    return stroke
  }
}

extension Chord.Modifier {
  var flag: CGEventFlags {
    switch self {
    case .cmd: .maskCommand
    case .shift: .maskShift
    case .option: .maskAlternate
    case .control: .maskControl
    case .fn: .maskSecondaryFn
    }
  }
  var code: UInt16 {
    switch self {
    case .cmd: 55
    case .shift: 56
    case .option: 58
    case .control: 59
    case .fn: 63
    }
  }
}

extension SystemHotkey {
  /// The keys assigned to this shortcut in System Settings, or a problem when it is turned off.
  func assigned() throws -> (code: UInt16, flags: CGEventFlags) {
    typealias Read = @convention(c) (Int32, UnsafeMutablePointer<UInt16>?, UnsafeMutablePointer<UInt16>, UnsafeMutablePointer<UInt32>) -> Int32
    typealias Enabled = @convention(c) (Int32) -> Bool
    let everywhere = UnsafeMutableRawPointer(bitPattern: -2)
    guard let read = dlsym(everywhere, "CGSGetSymbolicHotKeyValue"),
      let enabled = dlsym(everywhere, "CGSIsSymbolicHotKeyEnabled")
    else { throw Problem("macOS didn't share its keyboard shortcuts. Use press instead.") }
    guard unsafeBitCast(enabled, to: Enabled.self)(number) else {
      throw Problem("\(rawValue) is turned off in System Settings, Keyboard, Keyboard Shortcuts.")
    }
    var character: UInt16 = 0
    var code: UInt16 = 0
    var flags: UInt32 = 0
    guard unsafeBitCast(read, to: Read.self)(number, &character, &code, &flags) == 0, code != 0xFFFF else {
      throw Problem("\(rawValue) has no keys assigned in System Settings.")
    }
    return (code, CGEventFlags(rawValue: UInt64(flags)))
  }
}
