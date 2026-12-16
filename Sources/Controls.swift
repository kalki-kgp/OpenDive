import AppKit
import ApplicationServices

/// A button, field or menu item on screen, as the app itself reports it.
struct Control: Equatable, Sendable {
  /// What the two ends of a slider stand for.
  var range: [String]?
  var kind: String
  var name: String
  var frame: CGRect
  var note = ""
}

/// Lists what can be clicked, with exact positions. Pictures alone leave a small model guessing
/// between neighbouring buttons. Only names are read, never what's written in a field.
enum ControlReader {
  private static let kinds: [String: String] = [
    kAXButtonRole: "button", kAXCheckBoxRole: "checkbox", kAXRadioButtonRole: "option", kAXPopUpButtonRole: "pop-up",
    kAXMenuButtonRole: "menu button", kAXTextFieldRole: "field", kAXTextAreaRole: "text area", kAXComboBoxRole: "field",
    "AXLink": "link", kAXSliderRole: "slider", kAXIncrementorRole: "stepper", kAXDisclosureTriangleRole: "disclosure",
    kAXMenuItemRole: "menu item", kAXMenuBarItemRole: "menu", kAXRowRole: "row", kAXTabGroupRole: "",
  ]
  /// Kinds worth listing without a name. Their label usually stands beside them.
  private static let labelled: Set<String> = ["field", "text area", "pop-up", "slider", "stepper", "checkbox", "password field"]
  private static let attributes =
    [
      kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXPositionAttribute,
      kAXSizeAttribute, kAXChildrenAttribute, kAXEnabledAttribute, kAXFocusedAttribute, kAXValueAttribute,
      kAXPlaceholderValueAttribute, kAXHelpAttribute,
    ] as [String]

  /// What's in front on one display. Gives up after the time given, with what it has so far.
  static func visible(process: pid_t, in display: CGRect, window title: String? = nil, limit: Int = 110, seconds: Double = 0.35) -> [Control] {
    let end = ProcessInfo.processInfo.systemUptime + seconds
    let app = AXUIElementCreateApplication(process)
    AXUIElementSetMessagingTimeout(app, 0.15)
    var found: [Control] = []
    // An open menu covers everything else, so it's listed alone.
    if let bar = element(app, kAXMenuBarAttribute) {
      let items = children(bar).compactMap { read($0) }
      if let open = items.first(where: { $0.selected }), let menu = children(open.element).first {
        collect(menu, clip: display, into: &found, limit: limit, end: end)
        if !found.isEmpty { return found }
      }
      found += items.compactMap { $0.control(clip: display) }
    }
    let window = title.map { title in children(app).first { read($0)?.title == title } } ?? element(app, kAXFocusedWindowAttribute) ?? element(app, kAXMainWindowAttribute)
    if let window, let item = read(window) {
      collect(window, clip: item.frame.intersection(display), into: &found, limit: limit, end: end)
    }
    return found
  }
  /// The icons at the right end of the menu bar, such as the clock, Wi-Fi and other apps' icons.
  /// Every running app has to be asked, which is slow, so use `StatusItems` for the last answer.
  static func statusItems() -> [Control] {
    NSWorkspace.shared.runningApplications.flatMap { app -> [Control] in
      let root = AXUIElementCreateApplication(app.processIdentifier)
      AXUIElementSetMessagingTimeout(root, 0.25)
      guard app.processIdentifier != ProcessInfo.processInfo.processIdentifier, let bar = element(root, "AXExtrasMenuBar") else { return [] }
      return children(bar).compactMap { read($0) }.compactMap { item in
        // The system's own icons sit inside unnamed groups. Other apps may not name theirs at all.
        var name = [item.title, item.about, item.hint].first { !$0.isEmpty } ?? label(inside: item)
        if name.isEmpty, item.role == kAXMenuBarItemRole { name = app.localizedName ?? "" }
        guard !name.isEmpty, item.frame.width > 3 else { return nil }
        return Control(kind: "menu bar icon", name: String(name.prefix(60)), frame: item.frame)
      }
    }
  }

  /// Finds the control meant by a name. Case and punctuation don't matter, and the start of a long
  /// name is enough when only one fits.
  static func find(_ name: String, in controls: [Control]) throws -> Control? {
    func simple(_ s: String) -> String {
      let kept = s.lowercased().filter { $0.isLetter || $0.isNumber }
      return kept.isEmpty ? s.trimmingCharacters(in: .whitespaces) : kept
    }
    let wanted = simple(name)
    let usable = controls.filter { !$0.name.isEmpty }
    for fits in [{ simple($0) == wanted }, { simple($0).hasPrefix(wanted) }, { simple($0).contains(wanted) }] as [(String) -> Bool] {
      var found = usable.filter { fits($0.name) }
      if found.count > 1 {
        // The same thing is often listed twice, such as a row and the text in it.
        let first = found[0].frame.insetBy(dx: -4, dy: -4)
        if found.allSatisfy({ first.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) }) { found = [found[0]] }
      }
      if found.count == 1 {
        guard !found[0].note.contains("disabled") else { throw Problem("“\(found[0].name)” is disabled right now.") }
        return found[0]
      }
      if found.count > 1 { throw Problem("\(found.count) things are called “\(name)”. Use the position of the one you mean.") }
    }
    // Fields often have no name, so "text area" means the only text area there is.
    let unnamed = controls.filter { $0.name.isEmpty && simple($0.kind) == wanted }
    if unnamed.count == 1 { return unnamed[0] }
    // "Save button" and "Place field" say what it is as well. That also tells two things with one name apart.
    let words = name.split(separator: " ")
    guard words.count > 1, let kind = words.last?.lowercased(), ActionParser.kinds.contains(kind) else { return nil }
    let short = words.dropLast().joined(separator: " ")
    return try find(short, in: controls.filter { $0.kind.contains(kind) }) ?? find(short, in: controls)
  }

  /// The control at a point. The smallest one, since a button can stand in a row.
  static func at(_ point: CGPoint, in controls: [Control]) -> Control? {
    controls.filter { !$0.name.isEmpty && $0.kind != "scroll area" && $0.frame.contains(point) }
      .min { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
  }
  /// How far the control at this point has moved since it was listed. Nothing when there is no
  /// control there, or when it can't be told apart from another one.
  static func shift(of point: CGPoint, from before: [Control], to now: [Control]) -> CGVector {
    guard let meant = at(point, in: before) else { return .zero }
    let same = { (control: Control) in control.kind == meant.kind && control.name == meant.name }
    guard before.filter(same).count == 1, let there = now.first(where: same), now.filter(same).count == 1 else { return .zero }
    return CGVector(dx: there.frame.midX - meant.frame.midX, dy: there.frame.midY - meant.frame.midY)
  }

  /// Names each unnamed control after the words to its left, or just above it.
  static func label(_ controls: [Control], with words: [(text: String, frame: CGRect)]) -> [Control] {
    controls.map { control in
      guard control.name.isEmpty, labelled.contains(control.kind) else { return control }
      let frame = control.frame
      let beside = words.filter { abs($0.frame.midY - frame.midY) < max(12, frame.height / 2) && $0.frame.midX < frame.minX + 8 && frame.minX - $0.frame.maxX < 600 }
        .max { $0.frame.maxX < $1.frame.maxX }
      let above = words.filter { (-2..<24).contains(frame.minY - $0.frame.maxY) && abs($0.frame.minX - frame.minX) < 16 }
        .max { $0.frame.maxY < $1.frame.maxY }
      var named = control
      named.name = String((beside ?? above)?.text.prefix(60) ?? "")
      return named
    }
  }

  static func text(_ controls: [Control], _ space: PictureSpace) -> String {
    controls.map { control in
      let spot = space.spot(CGPoint(x: control.frame.midX, y: control.frame.midY))
      var notes = control.note.isEmpty ? [] : [control.note]
      if control.kind == "slider" {
        let wide = control.frame.width >= control.frame.height
        let (low, high) = (space.spot(CGPoint(x: control.frame.minX, y: control.frame.maxY)), space.spot(CGPoint(x: control.frame.maxX, y: control.frame.minY)))
        let ends = control.range ?? ["lowest", "highest"]
        notes.append(
          wide ? "\(ends[0]) is at x \(Int(low.x.rounded())), \(ends[1]) at x \(Int(high.x.rounded()))" : "\(ends[0]) is at y \(Int(low.y.rounded())), \(ends[1]) at y \(Int(high.y.rounded()))")
      }
      let note = notes.isEmpty ? "" : " (\(notes.joined(separator: ", ")))"
      return "\(control.name.isEmpty ? "" : "\"\(control.name)\" ")\(control.kind) \(Int(spot.x.rounded())),\(Int(spot.y.rounded()))\(note)"
    }.joined(separator: "\n")
  }

  // MARK: Reading

  private struct Item {
    var element: AXUIElement
    var role = ""
    var subrole = ""
    var title = ""
    var about = ""
    var hint = ""
    var frame = CGRect.zero
    var children: [AXUIElement] = []
    var enabled = true
    var focused = false
    var number: Double?
    var words = ""
    /// What a pop-up, slider or stepper is set to.
    var setting = ""
    var range: (Double, Double)?
    var selected: Bool { role == kAXMenuBarItemRole && ControlReader.flag(element, kAXSelectedAttribute) }

    func control(clip: CGRect, kind: String? = nil) -> Control? {
      guard let kind = kind ?? ControlReader.kinds[role], !kind.isEmpty, frame.width > 3, frame.height > 3,
        clip.contains(CGPoint(x: frame.midX, y: frame.midY))
      else { return nil }
      var name = [title, about, hint].first { !$0.isEmpty } ?? ""
      let windowButtons = [
        kAXCloseButtonSubrole: "Close window", kAXMinimizeButtonSubrole: "Minimise window", kAXFullScreenButtonSubrole: "Full screen", kAXZoomButtonSubrole: "Full screen",
      ]
      if let known = windowButtons[subrole] { name = known }
      if role == kAXRowRole { name = ControlReader.label(inside: self) }
      let isField = role == kAXTextFieldRole || role == kAXTextAreaRole || role == kAXComboBoxRole
      // Nothing to say about an unnamed button. The picture has to do.
      guard !name.isEmpty || ControlReader.labelled.contains(kind) else { return nil }
      var notes: [String] = []
      if !setting.isEmpty, setting != name { notes.append("now \(setting.prefix(40))") }
      if role == kAXCheckBoxRole || role == kAXRadioButtonRole, let number { notes.append(number == 0 ? "off" : "on") }
      if focused, isField { notes.append("typing goes here") }
      if !enabled { notes.append("disabled") }
      return Control(
        range: range.map { [ControlReader.short($0.0), ControlReader.short($0.1)] },
        kind: subrole == kAXSecureTextFieldSubrole ? "password field" : kind,
        name: String(name.replacingOccurrences(of: "\n", with: " ").prefix(60)), frame: frame, note: notes.joined(separator: ", "))
    }
  }
  private static func collect(_ root: AXUIElement, clip: CGRect, into found: inout [Control], limit: Int, end: Double) {
    var waiting = [root]
    var next = 0
    var words: [(text: String, frame: CGRect)] = []
    let first = found.count
    defer { found = Array(found[..<first]) + label(Array(found[first...]), with: words) }
    while next < waiting.count, next < 2_500, found.count < limit, ProcessInfo.processInfo.systemUptime < end {
      defer { next += 1 }
      guard let item = read(waiting[next]) else { continue }
      // A part that's scrolled out of view has nothing to click inside it either.
      if next > 0, item.frame.width > 0, item.frame.height > 0, !item.frame.intersects(clip) { continue }
      if !item.words.isEmpty { words.append((item.words, item.frame)) }
      if next > 0, let control = item.control(clip: clip) { found.append(control) }
      if item.role == kAXScrollAreaRole, item.frame.height > 60, let bar = element(item.element, kAXVerticalScrollBarAttribute),
        let place = read(bar)?.number, let more = [place < 0.99 ? "more below" : nil, place > 0.01 ? "more above" : nil].compactMap({ $0 }).joinedOrNil
      {
        found.append(Control(kind: "scroll area", name: "", frame: item.frame.intersection(clip), note: more))
      }
      waiting += item.children.prefix(300)
    }
  }
  private static func read(_ element: AXUIElement) -> Item? {
    var raw: CFArray?
    guard AXUIElementCopyMultipleAttributeValues(element, attributes as CFArray, AXCopyMultipleAttributeOptions(), &raw) == .success,
      let values = raw as? [AnyObject], values.count == attributes.count
    else { return nil }
    func words(_ i: Int) -> String { (values[i] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }
    var item = Item(element: element)
    (item.role, item.subrole, item.title, item.about) = (words(0), words(1), words(2), words(3))
    var (origin, size) = (CGPoint.zero, CGSize.zero)
    if CFGetTypeID(values[4]) == AXValueGetTypeID() { AXValueGetValue(values[4] as! AXValue, .cgPoint, &origin) }
    if CFGetTypeID(values[5]) == AXValueGetTypeID() { AXValueGetValue(values[5] as! AXValue, .cgSize, &size) }
    item.frame = CGRect(origin: origin, size: size)
    item.children = values[6] as? [AXUIElement] ?? []
    item.enabled = (values[7] as? Bool) ?? true
    item.focused = (values[8] as? Bool) ?? false
    item.number = (values[9] as? NSNumber)?.doubleValue
    switch item.role {
    case kAXPopUpButtonRole: item.setting = words(9)
    case kAXSliderRole:
      item.setting = item.number.map(short) ?? words(9)
      item.range = number(element, kAXMinValueAttribute).flatMap { low in number(element, kAXMaxValueAttribute).map { (low, $0) } }
    case kAXIncrementorRole: item.setting = item.number.map(short) ?? words(9)
    default: break
    }
    if item.role == kAXStaticTextRole { item.words = words(9) }
    item.hint = words(10).isEmpty ? words(11) : words(10)
    return item
  }
  /// The first words inside a list row.
  private static func label(inside row: Item) -> String {
    var waiting = row.children
    var next = 0
    while next < waiting.count, next < 12 {
      defer { next += 1 }
      guard let item = read(waiting[next]) else { continue }
      if let name = [item.words, item.title, item.about].first(where: { !$0.isEmpty }) { return name }
      waiting += item.children
    }
    return ""
  }
  private static func element(_ owner: AXUIElement, _ name: String) -> AXUIElement? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(owner, name as CFString, &value) == .success, let value,
      CFGetTypeID(value) == AXUIElementGetTypeID()
    else { return nil }
    return (value as! AXUIElement)
  }
  private static func children(_ owner: AXUIElement) -> [AXUIElement] {
    var value: CFTypeRef?
    AXUIElementCopyAttributeValue(owner, kAXChildrenAttribute as CFString, &value)
    return value as? [AXUIElement] ?? []
  }
  private static func short(_ number: Double) -> String { number.formatted(.number.precision(.fractionLength(0...2)).grouping(.never)) }
  private static func number(_ owner: AXUIElement, _ name: String) -> Double? {
    var value: CFTypeRef?
    AXUIElementCopyAttributeValue(owner, name as CFString, &value)
    return (value as? NSNumber)?.doubleValue
  }
  private static func flag(_ owner: AXUIElement, _ name: String) -> Bool {
    var value: CFTypeRef?
    AXUIElementCopyAttributeValue(owner, name as CFString, &value)
    return value as? Bool ?? false
  }
}

extension [String] {
  fileprivate var joinedOrNil: String? { isEmpty ? nil : joined(separator: ", ") }
}

/// The menu bar icons, asked for again in the background every so often. They rarely move.
final class StatusItems: @unchecked Sendable {
  private let lock = NSLock()
  private var items: [Control] = []
  private var asked = -Double.infinity

  func current(in display: CGRect) -> [Control] {
    let now = ProcessInfo.processInfo.systemUptime
    let (items, isOld) = lock.withLock {
      let old = now - asked > 20
      if old { asked = now }
      return (self.items, old)
    }
    if isOld {
      DispatchQueue.global(qos: .userInitiated).async {
        let new = ControlReader.statusItems()
        self.lock.withLock { self.items = new }
      }
    }
    return items.filter { display.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) }
  }
}

/// Notices a reply that has started going round in circles.
@MainActor struct LoopGuard {
  private var last = ""
  private var repeats = 0
  private var total = 0
  private var clicks: [String] = []
  static let most = 60

  /// Returns why to stop, when this step is one too many.
  mutating func take(_ action: Action) -> String? {
    if case .moreText = action { return nil }
    total += 1
    let name = Session.describe(action)
    repeats = name == last ? repeats + 1 : 1
    last = name
    // Pressing an arrow key many times is normal. Clicking one spot over and over isn't.
    let allowed: Int
    switch action {
    case .press, .scroll: allowed = 25
    case .move, .click, .confirm, .open, .hotkey, .text, .draw: allowed = 4
    default: allowed = 8
    }
    if repeats > allowed { return "you wrote “\(name)” again and again" }
    // The same few clicks in the same order, three times over.
    if case .click = action {
      clicks.append(name)
      for length in 2...10 where clicks.count >= length * 3 {
        let recent = clicks.suffix(length * 3)
        if zip(recent, recent.dropFirst(length)).allSatisfy({ $0 == $1 }) { return "you wrote the same \(length) clicks three times" }
      }
    }
    if total > Self.most { return "that was more than \(Self.most) steps without looking" }
    return nil
  }
}
