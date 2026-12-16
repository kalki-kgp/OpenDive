import Foundation

/// Turns a streamed reply into actions, one line at a time, so the first step can run while the
/// model is still writing the rest. Text blocks (`files write`, `files patch`) run until `END`.
struct ActionReader {
  /// Type the words of a `text` command while the model is still writing it.
  var typesLive = false
  private var buffer = ""
  private var isTyping = false
  private var block: (head: String, lines: [String])?
  private var finished = false

  /// Adds streamed text and returns the actions completed by it.
  mutating func feed(_ text: String) -> [Result<Action, Problem>] {
    buffer += text
    var out: [Result<Action, Problem>] = []
    while let end = buffer.firstIndex(where: \.isNewline) {
      let line = String(buffer[..<end])
      buffer = String(buffer[buffer.index(after: end)...])
      if isTyping {
        isTyping = false
        if !line.isEmpty { out.append(.success(.moreText(ActionParser.unescape(line)))) }
      } else if let item = take(line) {
        out.append(item)
      }
    }
    if typesLive, block == nil, let words = readyWords() { out.append(.success(words)) }
    return out
  }
  /// Whole words only, so half an escape such as `\n` is never typed.
  private mutating func readyWords() -> Action? {
    let started = isTyping
    if !started {
      guard buffer.hasPrefix("text "), buffer.count > 5 else { return nil }
    }
    let text = started ? Substring(buffer) : buffer.dropFirst(5)
    guard text.count >= 24, let gap = text.lastIndex(of: " "), gap > text.startIndex, text[..<gap].count >= 12 else { return nil }
    let words = ActionParser.unescape(String(text[..<gap]))
    buffer = String(text[gap...])
    isTyping = true
    return started ? .moreText(words) : .text(words)
  }

  /// Call once the reply has ended, to use a last line with no line break.
  mutating func finish() -> [Result<Action, Problem>] {
    var out: [Result<Action, Problem>] = []
    let last = buffer
    buffer = ""
    if isTyping {
      isTyping = false
      if !last.isEmpty { out.append(.success(.moreText(ActionParser.unescape(last)))) }
    } else if let item = take(last) {
      out.append(item)
    }
    if let open = block {
      block = nil
      out.append(.failure(Problem("“\(open.head)” has no END line, so it was not used.")))
    }
    return out
  }

  private mutating func take(_ raw: String) -> Result<Action, Problem>? {
    if var open = block {
      if raw.trimmingCharacters(in: .whitespaces) == "END" {
        block = nil
        return parse(open.head, body: open.lines.joined(separator: "\n"))
      }
      open.lines.append(raw)
      block = open
      return nil
    }
    let line = ActionParser.clean(raw)
    guard !line.isEmpty else { return nil }
    if ActionParser.opensBlock(line) {
      block = (line, [])
      return nil
    }
    return parse(line, body: nil)
  }

  private func parse(_ line: String, body: String?) -> Result<Action, Problem> {
    do { return .success(try ActionParser.parse(line, body: body)) } catch let problem as Problem {
      return .failure(problem)
    } catch { return .failure(Problem(error.localizedDescription)) }
  }
}

enum ActionParser {
  /// Drops code fences, bullets and numbering that models add around commands.
  static func clean(_ raw: String) -> String {
    var line = raw.trimmingCharacters(in: .whitespaces)
    if line.hasPrefix("```") { return "" }
    if line.count > 1, line.hasPrefix("`"), line.hasSuffix("`") {
      line = String(line.dropFirst().dropLast())
    }
    for bullet in ["- ", "* ", "• "] where line.hasPrefix(bullet) { line = String(line.dropFirst(2)) }
    if let mark = line.range(of: #"^\d{1,2}[.)] +"#, options: .regularExpression) {
      line.removeSubrange(mark)
    }
    return line.trimmingCharacters(in: .whitespaces)
  }

  static func opensBlock(_ line: String) -> Bool {
    let words = line.split(separator: " ", omittingEmptySubsequences: true)
    guard words.count >= 2, words[0].lowercased() == "files" else { return false }
    let verb = words[1].lowercased()
    return verb == "patch" || ((verb == "write" || verb == "append") && words.count == 3)
  }

  static func parse(_ line: String, body: String? = nil) throws -> Action {
    let (head, rest) = split(line)
    let verb = head.lowercased()
    switch verb {
    case "move": return try move(rest)
    case "angle":
      guard let value = number(rest), abs(value) <= 360 else {
        throw Problem("angle takes degrees between -360 and 360.")
      }
      return .angle(value)
    case "scroll":
      // A plain number goes down the page, as on the web. macOS counts the other way round.
      let parts = rest.lowercased().split { $0 == "," || $0 == " " }.map(String.init)
      let directions = ["up", "down", "left", "right"]
      let named = parts.first { directions.contains($0) }
      let amounts = parts.filter { !directions.contains($0) && $0 != "px" && $0 != "pixels" }.map(number)
      guard (named == nil ? 1...2 : 0...1).contains(amounts.count), !amounts.contains(nil) else {
        throw Problem("Write it as scroll down 300, or up, left or right.")
      }
      let first = amounts.first.flatMap { $0 } ?? 400
      switch named {
      case "up": return .scroll(dy: abs(first), dx: 0)
      case "down": return .scroll(dy: -abs(first), dx: 0)
      case "left": return .scroll(dy: 0, dx: abs(first))
      case "right": return .scroll(dy: 0, dx: -abs(first))
      default: return .scroll(dy: -first, dx: amounts.count == 2 ? -amounts[1]! : 0)
      }
    case "click", "doubleclick", "tripleclick", "rightclick":
      return try click(verb, rest)
    case "confirm":
      if rest.lowercased() == "cancel" { return .cancelConfirm }
      let (time, place) = split(rest)
      guard let ms = number(time), ms > 0, ms <= 60_000 else {
        throw Problem("Use confirm MILLISECONDS X,Y, or confirm cancel.")
      }
      let at = try spot(place)
      guard !at.isRelative else { throw Problem("confirm needs an absolute position.") }
      return .confirm(milliseconds: ms, at: at)
    case "drag":
      if let button = MouseButton(rawValue: rest.isEmpty ? "left" : rest.lowercased()) { return .holdButton(button) }
      // Two places. Words between them, such as "to" or "slider", don't matter.
      var places: [Spot] = []
      var left = rest
      while !left.isEmpty {
        let (word, tail) = startingName(left) ?? split(left)
        if let place = try? spot(word) { places.append(place) }
        left = tail
      }
      // Small models copy the whole line from the list, so the name's own position follows it.
      if places.count == 3, places[0].name != nil { places.remove(at: 1) }
      guard places.count == 2 else { throw Problem("Write it as drag X,Y X,Y or drag \"NAME\" X,Y.") }
      return .drag(places[0], to: places[1])
    case "release":
      guard rest.isEmpty else { throw Problem("release takes nothing after it. It lets go of everything.") }
      return .release
    case "press", "key": return .press(try chord(rest, needsKey: true))
    case "hold": return .hold(try chord(rest, needsKey: false))
    case "hotkey":
      guard let key = SystemHotkey(rawValue: rest.lowercased()) else {
        throw Problem("Unknown hotkey “\(rest)”.")
      }
      return .hotkey(key)
    case "text", "type":
      guard !rest.isEmpty else { throw Problem("text needs something to type.") }
      guard rest.utf8.count <= 20_000 else { throw Problem("That text is too long for one command.") }
      return .text(unescape(rest))
    case "sleep":
      guard let ms = rest.isEmpty ? 250 : number(rest), ms >= 0, ms <= 60_000 else {
        throw Problem("Use sleep MILLISECONDS, up to 60000.")
      }
      return .sleep(milliseconds: ms)
    case "wait":
      guard let time = number(rest), time >= 0, time < 1e12 else {
        throw Problem("Use wait TIME with the clock time shown next to the picture.")
      }
      return .wait(until: time)
    case "open":
      guard !rest.isEmpty, rest.count <= 120 else { throw Problem("open needs an app name.") }
      return .open(unquote(rest))
    case "display":
      guard let number = Int(rest), number > 0 else { throw Problem("Use display NUMBER from the display list.") }
      return .display(number)
    case "erase":
      let (id, tail) = split(rest)
      guard !id.isEmpty else { throw Problem("Use erase ID.") }
      return .erase(id: id, canvas: try canvasName(tail))
    case "clear": return .clear(canvas: try canvasName(rest))
    case "canvas": return .canvas(try canvas(rest))
    case "eraser", "pen", "pen2", "pen3", "pen4", "pen5", "pen6", "pen7", "write", "bg", "selection":
      return .ink(try ink(verb, rest))
    case "task": return .task(try task(rest))
    case "files": return .files(try files(rest, body: body))
    case "history": return .history(try history(rest))
    case "context":
      switch rest.lowercased() {
      case "left", "remaining", "": return .contextLeft
      case "new": return .newContext
      default: throw Problem("Use context left or context new.")
      }
    case "say":
      guard !rest.isEmpty else { throw Problem("say needs words.") }
      return .say(unquote(rest))
    case "status":
      guard !rest.isEmpty else { throw Problem("status needs a few words.") }
      return .status(String(unquote(rest).prefix(60)))
    case "done", "finish": return .done(rest.isEmpty ? nil : unquote(rest))
    default:
      if let kind = Mark.Kind(rawValue: verb) { return try mark(kind, rest) }
      throw Problem("“\(String(line.prefix(60)))” is not a command.", isProse: true)
    }
  }

  // MARK: Pointer

  private static func move(_ rest: String) throws -> Action {
    let (place, tail) = named(rest) ?? split(rest)
    let at = try spot(place)
    if tail.isEmpty { return .move(at, speed: nil) }
    guard let speed = number(tail), speed >= 1 else {
      throw Problem("Use move X,Y [SPEED]. Speed is at least 1 point per second.")
    }
    return .move(at, speed: speed)
  }

  /// What CONTROLS calls things, after their name.
  static let kinds: Set<String> = ["button", "menu", "item", "field", "icon", "bar", "row", "link", "checkbox", "option", "pop-up", "text", "area", "slider", "tab"]
  private static func click(_ verb: String, _ rest: String) throws -> Action {
    var button = verb == "rightclick" ? MouseButton.right : .left
    var count = verb == "doubleclick" ? 2 : verb == "tripleclick" ? 3 : 1
    var at: Spot?
    var rest = rest
    // The name can come first or after the button: click "Save", click right "notes.txt".
    if let quote = rest.firstIndex(where: quotes.contains), let (name, tail) = named(String(rest[quote...])) {
      at = try spot(name)
      // Small models copy the whole line from the list: "Save" button 512,300.
      rest = rest[..<quote] + " " + tail.split(separator: " ").filter { !kinds.contains($0.lowercased()) && !$0.contains(",") && !$0.hasPrefix("(") }
        .joined(separator: " ")
    }
    for word in rest.split(separator: " ").map({ $0.lowercased() }) {
      if let named = MouseButton(rawValue: word) {
        button = named
      } else if word == "double" || word == "x2" {
        count = 2
      } else if word == "triple" || word == "x3" {
        count = 3
      } else {
        at = try spot(word)
      }
    }
    return .click(button, at: at, count: count)
  }

  private static let quotes: Set<Character> = ["\"", "“", "”"]
  /// Splits `"Save As…" double` into the quoted name, quotes included, and what follows it.
  static func named(_ text: String) -> (String, String)? {
    guard let first = text.first, quotes.contains(first), let end = text.dropFirst().lastIndex(where: quotes.contains) else { return nil }
    return (String(text[...end]), text[text.index(after: end)...].trimmingCharacters(in: .whitespaces))
  }

  /// Like `named`, but ends at the first closing quote, for commands that take two names.
  private static func startingName(_ text: String) -> (String, String)? {
    guard let first = text.first, quotes.contains(first), let end = text.dropFirst().firstIndex(where: quotes.contains) else { return nil }
    return (String(text[...end]), text[text.index(after: end)...].trimmingCharacters(in: .whitespaces))
  }

  static func spot(_ text: String) throws -> Spot {
    if let (name, tail) = named(text) {
      let name = name.dropFirst().dropLast().trimmingCharacters(in: .whitespaces)
      guard !name.isEmpty, tail.isEmpty else { throw Problem("Put only the control's name in quotes.") }
      return Spot(x: 0, y: 0, name: name)
    }
    let parts = text.trimmingCharacters(in: CharacterSet(charactersIn: " ()[]"))
      .split(separator: ",", omittingEmptySubsequences: false)
      .map { $0.trimmingCharacters(in: .whitespaces) }
    guard parts.count == 2, let x = number(parts[0]), let y = number(parts[1]) else {
      throw Problem("“\(String(text.prefix(40)))” is not a position. Use X,Y.")
    }
    func relative(_ s: String) -> Bool { s.hasPrefix("+") || s.hasPrefix("-") }
    return Spot(x: x, y: y, relativeX: relative(parts[0]), relativeY: relative(parts[1]))
  }

  // MARK: Keyboard

  static func chord(_ text: String, needsKey: Bool) throws -> Chord {
    var chord = Chord()
    let cleaned = text.lowercased().replacingOccurrences(of: " ", with: "")
    // "cmd++" means the plus key with cmd held.
    let usesPlus = cleaned == "+" || cleaned.hasSuffix("++")
    var parts = cleaned.split(separator: "+").map(String.init)
    if usesPlus { parts.append("plus") }
    let aliases: [String: Chord.Modifier] = [
      "command": .cmd, "⌘": .cmd, "super": .cmd, "meta": .cmd, "win": .cmd, "alt": .option,
      "opt": .option, "⌥": .option, "ctrl": .control, "⌃": .control, "⇧": .shift,
    ]
    for part in parts {
      if let modifier = Chord.Modifier(rawValue: part) ?? aliases[part] {
        chord.modifiers.insert(modifier)
      } else if chord.key.isEmpty {
        chord.key = KeyNames.canonical(part)
      } else {
        throw Problem("“\(text)” names more than one key. Press them one after another.")
      }
    }
    guard !chord.key.isEmpty || !chord.modifiers.isEmpty else { throw Problem("Which key?") }
    if !chord.key.isEmpty, !KeyNames.isKnown(chord.key) {
      throw Problem("Unknown key “\(chord.key)”. Use text for words.")
    }
    _ = needsKey  // A lone modifier is a real key press too, such as tapping option.
    return chord
  }

  // MARK: Drawing

  /// Reads `X1,Y1,X2,Y2 [COLOR] [fill COLOR] [stroke COLOR] [width N] [id NAME] [on CANVAS] [: TEXT]`.
  private static func mark(_ kind: Mark.Kind, _ rest: String) throws -> Action {
    var mark = Mark(kind: kind, points: [])
    var spec = rest
    if kind == .label || kind == .platter, let colon = rest.firstIndex(of: ":") {
      mark.text = unescape(
        String(rest[rest.index(after: colon)...]).trimmingCharacters(in: .whitespaces))
      spec = String(rest[..<colon])
    }
    // box "Save" red goes around the control, wherever it is.
    var target: Spot?
    if [.box, .circle, .label, .fill].contains(kind), let (name, tail) = named(spec.trimmingCharacters(in: .whitespaces)) {
      target = try spot(name)
      spec = tail
    }
    var words = tokens(spec)
    var numbers: [Double] = []
    while let first = words.first, first.contains(","), !first.hasPrefix("#") {
      let values = first.split(separator: ",").map { number(String($0)) }
      guard !values.contains(nil) else { throw Problem("\(kind.rawValue) has a bad position: \(first)") }
      numbers += values.map { $0! }
      words.removeFirst()
    }
    var canvas: String?
    while !words.isEmpty {
      let word = words.removeFirst()
      func next(_ what: String) throws -> String {
        guard !words.isEmpty else { throw Problem("\(word) needs \(what).") }
        return words.removeFirst()
      }
      func color() throws -> Tint {
        let name = try next("a colour")
        guard let tint = Tint(name) else { throw Problem("Unknown colour “\(name)”.") }
        return tint
      }
      func positive() throws -> Double {
        guard let value = number(try next("a number")), value > 0 else {
          throw Problem("\(word) needs a positive number.")
        }
        return value
      }
      switch word.lowercased() {
      case "fill": mark.fill = try color()
      case "stroke": mark.stroke = try color()
      case "tint": mark.color = try color()
      case "width": mark.width = try positive()
      case "size": mark.size = try positive()
      case "radius": mark.corner = try positive()
      case "id": mark.id = try next("a name")
      case "on": canvas = try next("a canvas name")
      case "font": mark.font = try next("a font name")
      case "emphasized", "bold": mark.emphasized = true
      case "style":
        let name = try next("a text style")
        guard let style = TextStyle(rawValue: name.lowercased()) else {
          throw Problem("Unknown text style “\(name)”.")
        }
        mark.style = style
      default:
        guard let tint = Tint(word) else { throw Problem("\(kind.rawValue) doesn't understand “\(word)”.") }
        mark.color = tint
      }
    }
    if let target {
      guard numbers.isEmpty, kind != .label || !mark.text.isEmpty else {
        throw Problem("Give \(kind.rawValue) either a name in quotes or positions\(kind == .label ? ", then : TEXT" : "").")
      }
      mark.points = [target]
      return .draw(mark, canvas: canvas)
    }
    func pair(_ i: Int) -> Spot { Spot(x: numbers[i], y: numbers[i + 1]) }
    switch kind {
    case .box, .fill, .rect, .platter:
      guard numbers.count == 4, numbers[2] > numbers[0], numbers[3] > numbers[1] else {
        throw Problem("Use \(kind.rawValue) X1,Y1,X2,Y2 from top left to bottom right.")
      }
      mark.points = [pair(0), pair(2)]
    case .line:
      guard numbers.count == 4, numbers[0] != numbers[2] || numbers[1] != numbers[3] else {
        throw Problem("Use line X1,Y1,X2,Y2 with two different ends.")
      }
      mark.points = [pair(0), pair(2)]
    case .polyline:
      guard numbers.count >= 4, numbers.count.isMultiple(of: 2) else {
        throw Problem("Use polyline X1,Y1 X2,Y2 … with at least two points.")
      }
      mark.points = stride(from: 0, to: numbers.count, by: 2).map(pair)
    case .circle:
      guard numbers.count == 3, numbers[2] > 0 else { throw Problem("Use circle X,Y,RADIUS.") }
      mark.points = [pair(0)]
      mark.radius = numbers[2]
    case .arc:
      guard numbers.count == 5, numbers[2] > 0 else { throw Problem("Use arc X,Y,RADIUS,START,END.") }
      mark.points = [pair(0)]
      (mark.radius, mark.start, mark.end) = (numbers[2], numbers[3], numbers[4])
    case .label:
      guard numbers.count == 2, !mark.text.isEmpty else { throw Problem("Use label X,Y [COLOR] : TEXT.") }
      mark.points = [pair(0)]
    }
    return .draw(mark, canvas: canvas)
  }

  private static func canvasName(_ text: String) throws -> String? {
    if text.isEmpty { return nil }
    let (on, name) = split(text)
    guard on.lowercased() == "on", !name.isEmpty else { throw Problem("Use on CANVAS to name a canvas.") }
    return unquote(name)
  }

  private static func canvas(_ rest: String) throws -> CanvasAction {
    let (verb, tail) = split(rest)
    switch verb.lowercased() {
    case "list": return .list
    case "open":
      let (id, title) = split(tail)
      guard id.range(of: #"^[A-Za-z0-9_-]{1,40}$"#, options: .regularExpression) != nil else {
        throw Problem("A canvas name uses letters, numbers, - and _.")
      }
      return .open(id, title: title.isEmpty ? nil : unquote(title))
    case "close":
      guard !tail.isEmpty else { throw Problem("Use canvas close NAME.") }
      return .close(tail)
    default: throw Problem("Use canvas open NAME [TITLE], canvas close NAME or canvas list.")
    }
  }

  private static func ink(_ verb: String, _ rest: String) throws -> InkAction {
    if verb == "bg" {
      let (first, second) = split(rest)
      switch first.lowercased() {
      case "off": return .background(nil)
      case "on" where second.isEmpty: return .background(Tint("black"))
      case "on":
        guard let tint = Tint(second) else { throw Problem("Unknown colour “\(second)”.") }
        return .background(tint)
      default: throw Problem("Use bg on [COLOR] or bg off.")
      }
    }
    if verb == "selection" {
      let (first, second) = split(rest)
      switch first.lowercased() {
      case "copy": return .copySelection
      case "cut": return .cutSelection
      case "paste": return .paste(second.isEmpty ? nil : try spot(second))
      default:
        let points = try tokens(rest).map(spot)
        guard points.count >= 3 else { throw Problem("A selection needs at least three points around the ink.") }
        return .select(points)
      }
    }
    if verb == "write" {
      guard let colon = rest.firstIndex(of: ":") else { throw Problem("Use write X,Y [COLOR] [SIZE] : TEXT.") }
      var words = tokens(String(rest[..<colon]))
      guard !words.isEmpty else { throw Problem("write needs a position.") }
      let at = try spot(words.removeFirst())
      var color: Tint?
      var size: Double?
      for word in words {
        if let tint = Tint(word) { color = tint } else if let n = number(word), n > 0 { size = n } else {
          throw Problem("write doesn't understand “\(word)”.")
        }
      }
      let text = unescape(String(rest[rest.index(after: colon)...]).trimmingCharacters(in: .whitespaces))
      guard !text.isEmpty else { throw Problem("write needs text after the colon.") }
      return .write(text, at: at, color: color, size: size)
    }
    let tool = InkTool(rawValue: verb)!
    var words = tokens(rest)
    if words.first?.lowercased() == "up" { return .lift(tool) }
    if words.first?.lowercased() == "move", words.count == 2 { return .move(tool, try spot(words[1])) }
    var lift = true
    var color: Tint?
    var size: Double?
    var speed: Double?
    var points: [Spot] = []
    if words.first?.lowercased() == "down" {
      lift = false
      words.removeFirst()
    }
    for word in words {
      if word.hasPrefix("@") {
        guard let value = number(String(word.dropFirst())), (1...10_000).contains(value) else {
          throw Problem("Ink speed is @1 to @10000.")
        }
        speed = value
      } else if word.contains(",") {
        points.append(try spot(word))
      } else if let tint = Tint(word) {
        color = tint
      } else if let n = number(word), n > 0 {
        size = n
      } else {
        throw Problem("\(verb) doesn't understand “\(word)”.")
      }
    }
    guard !points.isEmpty else { throw Problem("\(verb) needs at least one point.") }
    return .stroke(tool, points, color: color, size: size, speed: speed, lift: lift)
  }

  // MARK: Work

  private static func task(_ rest: String) throws -> TaskAction {
    let (verb, tail) = split(rest)
    func id(_ text: String) throws -> Int {
      guard let value = Int(text.replacingOccurrences(of: "#", with: "")), value > 0 else {
        throw Problem("task \(verb) needs a task number.")
      }
      return value
    }
    switch verb.lowercased() {
    case "new":
      guard !tail.isEmpty else { throw Problem("Use task new TITLE.") }
      return .new(unquote(tail))
    case "title":
      let (number, title) = split(tail)
      guard !title.isEmpty else { throw Problem("Use task title NUMBER TITLE.") }
      return .title(try id(number), unquote(title))
    case "activate": return .activate(try id(tail))
    case "queue": return .queue(try id(tail))
    case "show": return .show(try id(tail))
    case "stop":
      let (number, reason) = split(tail)
      guard let value = StopReason(rawValue: reason.isEmpty ? "success" : reason.lowercased()) else {
        throw Problem("A task stops with success or paused.")
      }
      return .stop(try id(number), value)
    case "list":
      let (first, text) = split(tail)
      if let state = TaskState(rawValue: first.lowercased()) {
        return .list(state, text: text.isEmpty ? nil : text)
      }
      return .list(nil, text: tail.isEmpty ? nil : tail)
    default: throw Problem("task can new, title, activate, queue, stop, list or show.")
    }
  }

  private static func files(_ rest: String, body: String?) throws -> FileAction {
    let (verb, tail) = split(rest)
    switch verb.lowercased() {
    case "list": return .list(tail)
    case "patch":
      guard let body else { throw Problem("files patch needs lines, then END.") }
      return .patch(body)
    case "write", "append":
      let (path, inline) = split(tail)
      guard !path.isEmpty else { throw Problem("files \(verb) needs a file name.") }
      let text = body ?? unescape(inline)
      return verb.lowercased() == "write" ? .write(path, text) : .append(path, text)
    case "read":
      let words = tail.split(separator: " ").map(String.init)
      guard let path = words.first else { throw Problem("files read needs a file name.") }
      let numbers = words.dropFirst().map { Int($0) }
      guard numbers.count <= 2, !numbers.contains(nil), numbers.allSatisfy({ $0! >= 0 }) else {
        throw Problem("Use files read NAME [FIRST_LINE] [LINES].")
      }
      return .read(path, offset: numbers.first.map { max(0, $0! - 1) } ?? 0, limit: numbers.count == 2 ? numbers[1] : nil)
    case "search":
      guard let marker = tail.range(of: "-- ") else { throw Problem("Use files search [FOLDER] -- WORDS.") }
      return .search(
        tail[..<marker.lowerBound].trimmingCharacters(in: .whitespaces), String(tail[marker.upperBound...]))
    default: throw Problem("files can list, read, write, append, search or patch.")
    }
  }

  private static func history(_ rest: String) throws -> HistoryAction {
    let (verb, tail) = split(rest)
    switch verb.lowercased() {
    case "windows": return .windows(limit: Int(tail) ?? 20)
    case "item":
      guard let id = Int(tail) else { throw Problem("history item needs a number.") }
      return .item(id)
    case "items", "search":
      var query = HistoryQuery()
      var head = tail
      if let marker = tail.range(of: "-- ") {
        query.text = String(tail[marker.upperBound...])
        head = String(tail[..<marker.lowerBound])
      }
      for word in head.split(separator: " ") {
        let pair = word.split(separator: "=", maxSplits: 1).map(String.init)
        guard pair.count == 2 else { throw Problem("history items takes name=value, then -- WORDS.") }
        switch pair[0].lowercased() {
        case "window": query.window = Int(pair[1])
        case "task": query.task = Int(pair[1])
        case "role": query.role = pair[1].lowercased()
        case "limit": query.limit = min(100, max(1, Int(pair[1]) ?? 20))
        case "order": query.newestFirst = pair[1].lowercased() != "ascending"
        default: throw Problem("history items doesn't know “\(pair[0])”.")
        }
      }
      return .items(query)
    default: throw Problem("history can list windows, items or one item.")
    }
  }

  // MARK: Words

  static func split(_ text: String) -> (String, String) {
    let trimmed = text.trimmingCharacters(in: .whitespaces)
    guard let gap = trimmed.firstIndex(where: \.isWhitespace) else { return (trimmed, "") }
    return (
      String(trimmed[..<gap]), trimmed[gap...].trimmingCharacters(in: .whitespaces)
    )
  }
  /// Splits on spaces, keeping "quoted words" together.
  static func tokens(_ text: String) -> [String] {
    var out: [String] = []
    var word = ""
    var quoted = false
    for c in text {
      if c == "\"" {
        quoted.toggle()
      } else if c.isWhitespace && !quoted {
        if !word.isEmpty { out.append(word) }
        word = ""
      } else {
        word.append(c)
      }
    }
    if !word.isEmpty { out.append(word) }
    return out
  }
  static func number(_ text: String) -> Double? {
    guard let value = Double(text.trimmingCharacters(in: .whitespaces)), value.isFinite else { return nil }
    return value
  }
  static func unquote(_ text: String) -> String {
    guard text.count >= 2, text.hasPrefix("\""), text.hasSuffix("\"") else { return text }
    return String(text.dropFirst().dropLast())
  }
  /// `\n`, `\t` and `\\` inside one-line text.
  static func unescape(_ text: String) -> String {
    var out = ""
    var escaping = false
    for c in text {
      if escaping {
        switch c {
        case "n": out.append("\n")
        case "t": out.append("\t")
        case "\\": out.append("\\")
        default: out += "\\" + String(c)
        }
        escaping = false
      } else if c == "\\" {
        escaping = true
      } else {
        out.append(c)
      }
    }
    return escaping ? out + "\\" : out
  }
}

/// Names models use for keys. `Keyboard` maps them to key codes on the current layout.
enum KeyNames {
  static let special: [String: UInt16] = [
    "return": 36, "tab": 48, "space": 49, "delete": 51, "escape": 53, "forwarddelete": 117,
    "enter": 76, "left": 123, "right": 124, "down": 125, "up": 126, "home": 115, "end": 119,
    "pageup": 116, "pagedown": 121, "help": 114, "capslock": 57, "volumeup": 72,
    "volumedown": 73, "mute": 74, "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97,
    "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111, "f13": 105, "f14": 107,
    "f15": 113, "f16": 106, "f17": 64, "f18": 79, "f19": 80, "f20": 90,
  ]
  private static let aliases = [
    "esc": "escape", "backspace": "delete", "del": "delete", "spacebar": "space", "arrowleft": "left",
    "arrowright": "right", "arrowup": "up", "arrowdown": "down", "page_up": "pageup",
    "page_down": "pagedown", "pgup": "pageup", "pgdn": "pagedown", "forward_delete": "forwarddelete",
    "plus": "+", "minus": "-", "comma": ",", "period": ".", "slash": "/", "caps_lock": "capslock",
  ]
  static func canonical(_ name: String) -> String { aliases[name] ?? name }
  static func isKnown(_ name: String) -> Bool { special[name] != nil || name.count == 1 }
}
