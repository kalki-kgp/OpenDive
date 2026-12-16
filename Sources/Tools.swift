import Foundation

/// One call from the model, as every server with tool calling returns it.
struct ToolCall: Equatable {
  var id: String
  var name: String
  /// The settings as JSON text. Incomplete while the model is still writing.
  var arguments: String
  var line: String { "\(name) \(arguments)" }
}

/// What a call led to. Every call gets exactly one answer.
struct ToolAnswer: Equatable {
  var id: String
  var text: String
}

/// The tools a model gets. Servers describe them to each model in the form it was trained on and
/// turn its reply back into `ToolCall`s, so no model has to learn a format of ours.
///
/// There are only five, because every one is read again in every request. Everything done on the
/// Mac goes through `act`, as a list of short steps, so a model writes several at once. Steps that
/// few jobs need are explained when the model asks for them with `more_steps`.
struct Tool {
  enum Kind {
    case text, steps
    case choice([String])
  }
  struct Field {
    var name: String
    var kind = Kind.text
    var about = ""
    var isOptional = false
  }
  var name: String
  var about: String
  var fields: [Field]

  static func list(_ preferences: Preferences) -> [Tool] {
    let groups = Group.allCases.filter { $0.isOn(preferences) }
    let lasting = Field(name: "lasting", kind: .choice(["yes", "no"]), about: "yes if their answer will stay true, such as their usual app. It is saved, so you never ask again")
    return [
      Tool(
        name: "act",
        about: "Do steps on the Mac, in order. Give every step you are sure about and leave out only those that depend on something you can't see yet. "
          + "Then you get the results and a new picture.",
        fields: [
          Field(name: "doing", about: "A few words, such as Saving the file"),
          Field(
            name: "steps", kind: .steps,
            about: #"Such as ["open Notes","press cmd+n","type Hello there","press cmd+s"]. Also "click Save", "click 512,300", "double_click Report.pdf", "#
              + #""right_click 512,300", "drag 100,200 to 300,200", "scroll down 400", "wait 2""#),
        ]),
      Tool(name: "ask", about: "Ask the person something.", fields: [Field(name: "question")] + (groups.contains(.memory) ? [lasting] : [])),
      Tool(name: "say", about: "Answer when there is nothing to do on the Mac.", fields: [Field(name: "message")]),
      Tool(
        name: "done", about: "Finish, when the picture shows the result.",
        fields: [Field(name: "message")]),
      Tool(
        name: "more_steps", about: "Learn more steps for act. " + groups.map { "\($0.rawValue): \($0.about)." }.joined(separator: " "),
        fields: [Field(name: "group", kind: .choice(groups.map(\.rawValue)))]),
    ]
  }

  enum Group: String, CaseIterable {
    case drawing, memory, mac
    var about: String {
      switch self {
      case .drawing: "point things out or draw on the screen"
      case .memory: "what you saved, task lists, earlier conversations"
      case .mac: "hover, hold keys, system shortcuts, other displays"
      }
    }
    func isOn(_ preferences: Preferences) -> Bool {
      switch self {
      case .drawing: !preferences.disabledTools.isSuperset(of: ["drawing", "ink"])
      case .memory: !preferences.disabledTools.contains("tasks")
      case .mac: true
      }
    }
    func steps(_ preferences: Preferences) -> String {
      switch self {
      case .drawing: Instructions.drawing(preferences)
      case .memory: Instructions.memory
      case .mac: Instructions.mac
      }
    }
  }
}

// MARK: Reading a call

extension Tool {
  /// The settings of one call.
  struct Settings {
    private var values: [String: Any] = [:]
    let tool: Tool

    init(_ call: ToolCall, in tools: [Tool]) throws {
      guard let tool = tools.first(where: { $0.name == call.name }) else {
        throw Problem("There is no tool “\(call.name.prefix(40))”. There are: \(tools.map(\.name).joined(separator: ", ")). Everything on the Mac is a step of act.")
      }
      self.tool = tool
      guard let read = try? JSONSerialization.jsonObject(with: Data(call.arguments.utf8)) as? [String: Any] else {
        throw Problem("The settings for \(tool.name) are not complete JSON. The reply may have been cut off.")
      }
      // Models fill in settings they don't need with nothing.
      values = read.filter { !($0.value is NSNull) && ($0.value as? String)?.isEmpty != true }
      if let wrong = values.keys.sorted().first(where: { key in !tool.fields.contains { $0.name == key } }) {
        throw Problem("\(tool.name) has no setting “\(wrong.prefix(40))”. It takes \(tool.fields.map(\.name).joined(separator: ", ")).")
      }
    }
    func text(_ name: String) -> String? {
      values[name].map { $0 as? String ?? "\($0)" }?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    func needed(_ name: String) throws -> String {
      guard let text = text(name), !text.isEmpty else { throw Problem("\(tool.name) needs \(name).") }
      return text
    }
    func steps() throws -> [String] {
      guard let value = values["steps"] else { throw Problem("\(tool.name) needs steps.") }
      return Tool.lines(value)
    }
  }

  /// The steps as text, also when a model sends them as one text, or as `{"click": "Save"}`.
  static func lines(_ value: Any) -> [String] {
    switch value {
    case let list as [Any]: return list.flatMap { $0 is String ? [$0 as! String] : lines($0) }
    case let object as [String: Any]: return object.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }
    case let text as String:
      let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
      if trimmed.hasPrefix("["), let list = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)) as? [Any] { return list.flatMap(lines) }
      // Several steps in one text, with commas between them. Only before a word that starts a step, since text has commas too.
      let parts = trimmed.replacingOccurrences(of: #",\s+(?=(click|double_click|right_click|drag|scroll|type|press|open|wait) )"#, with: "\u{0}", options: .regularExpression)
      return parts.split { $0 == "\u{0}" || $0 == "\n" && !trimmed.hasPrefix("files ") }.map(String.init)
    default: return ["\(value)"]
    }
  }

  /// Reads one step. They are the text commands, with names that don't need quotes.
  static func actions(_ step: String) throws -> [Action] {
    let step = step.trimmingCharacters(in: .whitespacesAndNewlines)
    let (head, rest) = ActionParser.split(step)
    let verb = head.lowercased().replacingOccurrences(of: "_click", with: "click")
    /// A name as written, when the parser doesn't see a position or a quoted name in it.
    func name(_ text: String) -> Spot {
      if let spot = try? ActionParser.spot(text) { return spot }
      var name = text.trimmingCharacters(in: .whitespaces)
      // Small models copy the whole line from the list, its kind and position too: Place field 514,462
      if let place = name.range(of: #"\s+\d+(\.\d+)?,\s*\d+(\.\d+)?$"#, options: .regularExpression) {
        name.removeSubrange(place)
        var words = name.split(separator: " ").map(String.init)
        while words.count > 1, ActionParser.kinds.contains(words.last!.lowercased()) { words.removeLast() }
        name = words.joined(separator: " ")
      }
      return Spot(x: 0, y: 0, name: name)
    }
    switch verb {
    case "click", "doubleclick", "rightclick", "tripleclick":
      if let read = try? ActionParser.parse("\(verb) \(rest)"), case .click(_, let at, _) = read, at != nil || rest.isEmpty { return [read] }
      return [.click(verb == "rightclick" ? .right : .left, at: name(rest), count: verb == "doubleclick" ? 2 : verb == "tripleclick" ? 3 : 1)]
    case "move":
      return [(try? ActionParser.parse(step)) ?? .move(name(rest), speed: nil)]
    case "drag":
      if let read = try? ActionParser.parse(step) { return [read] }
      guard let to = rest.range(of: " to ", options: .backwards) else { throw Problem("Write it as drag TARGET to TARGET.") }
      return [.drag(name(String(rest[..<to.lowerBound])), to: name(String(rest[to.upperBound...])))]
    case "type":
      guard !rest.isEmpty else { throw Problem("type needs something to type.") }
      return [try ActionParser.parse("text \(rest)")]
    case "press":
      // press down 3
      let words = rest.split(separator: " ")
      if words.count == 2, let times = Int(words[1].filter(\.isNumber)), (1...25).contains(times) {
        return Array(repeating: try ActionParser.parse("press \(words[0])"), count: times)
      }
      return [try ActionParser.parse(step)]
    case "wait":
      guard let time = ActionParser.number(rest.filter { $0.isNumber || $0 == "." }), time <= 60 else { throw Problem("Write it as wait SECONDS, up to 60.") }
      return [.sleep(milliseconds: time * 1_000)]
    default:
      // Text for a file follows on the next lines.
      let parts = step.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
      if parts.count == 2, ActionParser.opensBlock(parts[0]) {
        let body = parts[1].hasSuffix("\nEND") ? String(parts[1].dropLast(4)) : parts[1]
        return [try ActionParser.parse(parts[0], body: body)]
      }
      do { return [try ActionParser.parse(step)] } catch let problem as Problem where problem.isProse {
        throw Problem("“\(step.prefix(60))” is not a step.")
      }
    }
  }

  /// A model that writes a call as ordinary text, in whatever format it knows. It must never be read aloud.
  static func looksLikeCall(_ text: String) -> Bool {
    text.range(of: #"<[|｜]?/?(tool|function|parameter|invoke)[\w｜▁]*[=|｜> ]|^\s*\{\s*"(name|tool|function)"\s*:"#, options: .regularExpression) != nil
  }
}

/// Hands out the steps of an `act` call while the model is still writing it, so the first one runs
/// at once and long text is typed along.
struct StepReader {
  private(set) var id: String?
  private var taken = 0
  private var typed = ""

  mutating func feed(_ call: ToolCall) -> [Result<Action, Problem>] {
    guard call.name == "act" else { return [] }
    if id != call.id { (id, taken, typed) = (call.id, 0, "") }
    guard let start = call.arguments.range(of: #""steps"\s*:\s*\["#, options: .regularExpression) else { return [] }
    var (whole, last) = ([String](), "")
    var (inside, escaped) = (false, false)
    scan: for letter in call.arguments[start.upperBound...] {
      if inside {
        if escaped { escaped = false } else if letter == "\\" { escaped = true } else if letter == "\"" {
          inside = false
          whole.append(last)
          continue
        }
        last.append(letter)
      } else {
        switch letter {
        case "\"": (inside, last) = (true, "")
        case "{", "[", "]": break scan  // Something else than plain steps. Wait for all of it.
        default: continue
        }
      }
    }
    var out = whole.dropFirst(taken).flatMap { take(Self.read($0) ?? "") }
    if inside, taken == whole.count, last.hasPrefix("type "), let gap = last.lastIndex(of: " "), let words = Self.read(String(last[..<gap])) {
      let text = String(words.dropFirst(5))
      if text.hasPrefix(typed), text.count - typed.count >= 12 { out.append(.success(more(text))) }
    }
    return out
  }
  /// The steps of the whole call that haven't been handed out yet.
  mutating func finish(_ call: ToolCall, _ steps: [String]) -> [Result<Action, Problem>] {
    if id != call.id { (id, taken, typed) = (call.id, 0, "") }
    return steps.dropFirst(taken).flatMap { take($0) }
  }

  private mutating func take(_ step: String) -> [Result<Action, Problem>] {
    taken += 1
    if !typed.isEmpty {
      defer { typed = "" }
      let text = ActionParser.unescape(String(step.dropFirst(5)))
      return text.count > typed.count ? [.success(more(text))] : []
    }
    do { return try Tool.actions(step).map { .success($0) } } catch { return [.failure(error as? Problem ?? Problem(error.localizedDescription))] }
  }
  private mutating func more(_ text: String) -> Action {
    defer { typed = text }
    let new = String(text.dropFirst(typed.count))
    return typed.isEmpty ? .text(new) : .moreText(new)
  }
  private static func read(_ text: String) -> String? {
    try? JSONSerialization.jsonObject(with: Data("\"\(text)\"".utf8), options: .fragmentsAllowed) as? String
  }
}

// MARK: Describing them to a server

extension Tool {
  /// Written by hand so the order never changes. Servers can then reuse what they read last time,
  /// and models see the settings in the order that makes sense.
  static func json(_ tools: [Tool]) -> String { "[" + tools.map(\.json).joined(separator: ",") + "]" }

  private var json: String {
    let settings = fields.map { field in
      var parts: [String]
      switch field.kind {
      case .text: parts = [#""type":"string""#]
      case .steps: parts = [#""type":"array","items":{"type":"string"}"#]
      case .choice(let options): parts = [#""type":"string","enum":["# + options.map(Self.quoted).joined(separator: ",") + "]"]
      }
      if !field.about.isEmpty { parts.append(#""description":"# + Self.quoted(field.about)) }
      return Self.quoted(field.name) + ":{" + parts.joined(separator: ",") + "}"
    }
    let needed = fields.filter { !$0.isOptional }.map { Self.quoted($0.name) }.joined(separator: ",")
    return #"{"type":"function","function":{"name":"# + Self.quoted(name) + #","description":"# + Self.quoted(about)
      + #","parameters":{"type":"object","properties":{"# + settings.joined(separator: ",") + #"},"required":["# + needed + "]}}}"
  }
  static func quoted(_ text: String) -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .withoutEscapingSlashes
    return String(decoding: (try? encoder.encode(text)) ?? Data("\"\"".utf8), as: UTF8.self)
  }
}
