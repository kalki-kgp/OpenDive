import Foundation
import SwiftUI

/// What the model is shown before it answers.
struct Look {
  var frames: [Frame] = []
  var thumbnails: [Data] = []
  var space: PictureSpace
  /// Facts that are hard to read from a picture, such as which app is in front.
  var facts = ""
}

/// What the session needs from the Mac. The tests replace it with something that touches nothing.
@MainActor protocol Hands: AnyObject {
  func look(after time: Double?) async throws -> Look
  /// Runs one step and describes the result, or throws a `Problem` the model can act on.
  func perform(_ action: Action, in look: Look) async throws -> String
  /// True when the user has clicked or typed since the picture was taken.
  func userActed(since time: Double) -> Bool
  func letGo() async
}

/// Runs a request from start to finish: look, ask the model, act, look again.
@MainActor final class Session: ObservableObject {
  enum State: Equatable { case idle, working, paused }
  @Published private(set) var state = State.idle
  /// What it's doing, for the pill under the composer.
  @Published private(set) var status = ""
  @Published private(set) var answer = ""
  @Published private(set) var problem: String?
  @Published private(set) var isThinking = false
  /// The model hasn't said anything for a while.
  @Published private(set) var isSlow = false
  @Published private(set) var used = TokenUse()
  @Published private(set) var contextUsed = 0
  @Published private(set) var cost = 0.0
  /// Seconds until the first words, and tokens each second after that, for the last reply.
  @Published private(set) var latency = 0.0
  @Published private(set) var speed = 0.0

  var preferences: Preferences
  let store: WorkStore
  private let hands: Hands
  private let makeEngine: (Connection) async throws -> any Engine
  var onSay: ((String) -> Void)?
  var onFinish: (() -> Void)?

  private var turns: [Turn] = []
  private var window: Int?
  private var work: Task<Void, Never>?
  /// Goes up whenever the user says something new. Steps from an older number are dropped.
  private var revision = 0
  private var waiting: [String] = []
  private(set) var request = ""
  private var taskID: Int?
  private var startNewWindow = false

  init(_ preferences: Preferences, store: WorkStore, hands: Hands, engine: @escaping (Connection) async throws -> any Engine = { try await $0.engine() }) {
    self.preferences = preferences
    self.store = store
    self.hands = hands
    makeEngine = engine
    store.limits = preferences.limits
  }

  // MARK: From the user

  /// Starts a request, or changes course when one is already running.
  func submit(_ text: String) {
    let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return }
    waiting.append(text)
    revision += 1
    problem = nil
    answer = ""
    let previous = work
    previous?.cancel()
    let mine = revision
    state = .working
    if previous == nil { status = "" }
    work = Task {
      // Let the step that was running finish letting go before anything new starts.
      await previous?.value
      guard mine == revision, !Task.isCancelled else { return }
      await run(mine)
    }
  }
  func pause() {
    guard state == .working else { return }
    halt(.paused)
    if let taskID { try? store.stop(taskID, .paused) }
    status = "Paused"
  }
  func resume() {
    guard state == .paused else { return }
    if let taskID { try? store.activate(taskID) }
    submit("Continue what you were doing. Check the picture first: earlier steps may already have worked.")
  }
  func stop() {
    guard state != .idle else { return }
    halt(.idle)
    if let taskID { try? store.stop(taskID, .paused) }
    taskID = nil
    waiting = []
    status = ""
    Log.shared.add(.info, "Stopped by the user")
    onFinish?()
  }
  private func halt(_ new: State) {
    revision += 1
    work?.cancel()
    state = new
    isThinking = false
    Task { await hands.letGo() }
  }
  /// Forgets the conversation. Tasks, files and history stay.
  func newConversation() {
    stop()
    state = .idle
    (turns, window, request, answer, problem, contextUsed) = ([], nil, "", "", nil, 0)
  }
  func dismissProblem() { problem = nil }
  func dismissAnswer() { answer = "" }
  /// Waits for the current work to end. For the tests.
  func finish() async { await work?.value }

  // MARK: The loop

  private func run(_ mine: Int) async {
    let began = ContinuousClock.now
    do {
      try await steps(mine)
    } catch is CancellationError {
      return
    } catch {
      guard mine == revision else { return }
      problem = error.localizedDescription
      Log.shared.add(.problem, error.localizedDescription)
      if let taskID { try? store.stop(taskID, .paused) }
    }
    guard mine == revision else { return }
    await hands.letGo()
    Log.shared.add(.info, String(format: "Finished after %.1fs", (ContinuousClock.now - began) / .seconds(1)))
    work = nil
    state = .idle
    isThinking = false
    status = ""
    onFinish?()
  }

  private func steps(_ mine: Int) async throws {
    guard let connection = preferences.connection else { throw Problem("Add a model in Settings first.") }
    let new = waiting.joined(separator: "\n")
    waiting = []
    request = new
    let log = Log.shared
    log.startRequest()
    log.add(.user, new)
    let engine = try await makeEngine(connection)
    try check(mine)
    if window == nil { window = try store.startWindow(model: connection.name) }
    _ = try store.record(window: window!, task: taskID, role: "user", new)

    let costBefore = cost
    var message = "REQUEST: \(new)"
    var acted: Double?
    var results: [String] = []
    var tried: [(picture: [UInt8], steps: [String])] = []
    var stuck = 0
    var checking = false
    var reminders = 0
    var lastSignature: [UInt8] = []

    for step in 1...max(1, preferences.maxSteps) {
      let look = try await hands.look(after: acted)
      try check(mine)
      // The same steps on the same picture will not start working on their own.
      let picture = look.frames.last?.signature ?? []
      if !results.isEmpty, Frame.change(picture, lastSignature) < 0.002 { stuck += 1 } else { stuck = 0 }
      lastSignature = picture

      let reply = try await ask(engine, connection, look, message: message, mine: mine)
      if let id = window {
        _ = try? store.record(window: id, task: taskID, role: "assistant", reply.text)
      }
      turns.append(Turn(role: .user, text: message))
      turns.append(Turn(role: .assistant, text: reply.text))
      acted = reply.acted
      results = reply.results

      if let end = reply.done {
        if !(reply.touched && preferences.checksResult) || checking && !reply.touched {
          return try complete(end)
        }
        checking = true
      } else if !reply.touched, !reply.wantsAnswer, reply.problems == 0 {
        // Only words. That's the answer, unless the model says what it will do next and then stops.
        guard reply.announced || !tried.isEmpty, !reply.text.contains("?") else { return try complete(nil) }
        guard reminders < 2 else {
          // Never call that done.
          if answer.isEmpty { throw Problem("\(connection.name) said what it would do, but did nothing more. Ask again, or choose another model.") }
          return try complete(nil)
        }
        reminders += 1
        answer = ""
        results = ["You described a step but did not do it. Carry on with commands now, or finish with done if the picture shows the result."]
      }
      // Doing the same from the same screen again means going in circles, even with other steps in between.
      let before = tried.filter { $0.steps == reply.steps && Frame.change($0.picture, picture) < 0.01 }.count
      if !reply.steps.isEmpty { tried.append((picture, reply.steps)) }
      guard stuck < 6, before < 3 else { throw Problem("OpenDive kept trying the same thing without getting further, so it stopped.") }

      let spent = cost - costBefore
      if preferences.costLimit > 0, spent >= preferences.costLimit {
        throw Problem("This job has cost \(spent.formatted(.currency(code: "USD").precision(.fractionLength(2)))), your limit for one job. Say “continue” to carry on.")
      }
      message = Self.report(results, checking: reply.done != nil, stuck: stuck, circles: before, left: preferences.maxSteps - step)
      if startNewWindow || contextUsed * 100 > connection.contextWindow * preferences.contextLimit {
        try renewWindow(connection)
      }
    }
    throw Problem("That took more than \(preferences.maxSteps) rounds, so OpenDive stopped. Say “continue” to carry on.")
  }

  static func report(_ results: [String], checking: Bool, stuck: Int, circles: Int = 0, left: Int) -> String {
    var lines = ["RESULTS"] + (results.isEmpty ? ["(no commands were read)"] : results)
    if checking { lines.append("Check the new picture, and in CONTROLS what each thing is set to now. If the request is finished, reply with done. If not, carry on.") }
    if stuck >= 2 { lines.append("The screen is not changing. Try a different way, or ask the person with say.") }
    if circles > 0 {
      lines.append("You have now done exactly these steps from this same screen \(circles + 1) times, and it did not finish the job. Something in them is wrong or missing. Read the screen and do it differently.")
    }
    if left <= 5 { lines.append("Only \(left) rounds are left.") }
    return lines.joined(separator: "\n")
  }

  private func complete(_ words: String?) throws {
    if let words {
      if answer.isEmpty { speak(words) }
      if let taskID { try store.stop(taskID, .success) }
      taskID = nil
    }
  }
  private func check(_ mine: Int) throws {
    try Task.checkCancellation()
    if mine != revision { throw CancellationError() }
  }
  private func speak(_ text: String) {
    answer = text
    Log.shared.add(.model, "Says: \(text)")
    onSay?(text)
  }

  // MARK: One exchange

  private struct Reply {
    var text = ""
    var results: [String] = []
    var steps: [String] = []
    var done: String??
    var touched = false
    /// A command asked for information, such as reading a file.
    var wantsAnswer = false
    /// It said what it is about to do.
    var announced = false
    var problems = 0
    /// Lines that were plain sentences and not commands.
    var prose = 0
    var acted: Double?
    /// An app was opened, so positions in this picture no longer mean anything.
    var isOutOfDate = false
  }

  private func ask(_ engine: any Engine, _ connection: Connection, _ look: Look, message: String, mine: Int) async throws -> Reply {
    let size = look.frames.last?.size ?? look.space.picture
    var system = Instructions.text(for: connection, preferences, picture: size)
    let briefing = try store.briefing()
    if !briefing.isEmpty { system += "\n\nWHAT YOU KNOW\n" + briefing }
    var note = look.facts.isEmpty ? message : look.facts + "\n\n" + message
    if look.frames.count > 1 {
      let ages = look.frames.map { String(format: "%.1fs", look.frames.last!.time - $0.time) }
      note = "The first \(look.frames.count) pictures are the screen \(ages.joined(separator: ", ")) ago, newest last.\n" + note
    }
    if !look.thumbnails.isEmpty { note = "The last \(look.thumbnails.count) small pictures are the other displays, only for looking.\n" + note }
    // Pictures go only with the newest message. Old ones are out of date, and dropping them keeps
    // the earlier text the same each time, which servers can reuse.
    let current = Turn(role: .user, text: note, pictures: look.frames.map(\.jpeg) + look.thumbnails)
    Log.shared.add(.request, "\(connection.name), \(look.frames.count) frames, \(turns.count / 2) earlier exchanges\n\(note)")

    isThinking = true
    let slow = Task {
      try await Task.sleep(for: .seconds(10))
      if mine == revision { isSlow = true }
    }
    defer {
      slow.cancel()
      if mine == revision { (isThinking, isSlow) = (false, false) }
    }
    var reply = Reply()
    // The safety rules need to see a whole text before it's typed.
    var reader = ActionReader(typesLive: preferences.safety == .off)
    var skipping = false
    var thought = ""
    let began = ContinuousClock.now
    var first = true
    var written = 0

    var loop = LoopGuard()
    var cut = false

    func take(_ items: [Result<Action, Problem>]) async throws {
      for item in items {
        try check(mine)
        if skipping { return }
        if case .success(let action) = item, let why = loop.take(action) {
          skipping = true
          cut = true
          reply.problems += 1
          reply.results.append("stopped: \(why). Look at the picture and work out each position again.")
          Log.shared.add(.problem, "Cut the reply short: \(why)")
          return
        }
        switch item {
        case .failure(let problem):
          reply.problems += 1
          reply.results.append("not understood: \(problem.text)")
          Log.shared.add(.problem, problem.text)
          // The steps after a command that could not be read would start from the wrong place.
          if problem.isProse { reply.prose += 1 } else { skipping = true }
        case .success(let action): skipping = try await run(action, look, &reply, mine)
        }
      }
    }
    stream: for try await event in engine.reply(to: EngineRequest(system: system, turns: turns + [current])) {
      try check(mine)
      // Leaving the loop also stops the model writing, so nothing more is paid for.
      if cut { break stream }
      switch event {
      case .thinking(let text): thought += text
      case .retry(let count, let why): Log.shared.add(.info, "Try \(count + 1): \(why)")
      case .usage(let use):
        used.input += use.input
        used.cached += use.cached
        used.output += use.output
        contextUsed = use.input + use.output
        written = use.output
        cost +=
          (Double(use.input - use.cached) * connection.inputPrice + Double(use.cached) * connection.cachedPrice
            + Double(use.output) * connection.outputPrice) / 1_000_000
      case .text(let text):
        if first {
          first = false
          latency = (ContinuousClock.now - began) / .seconds(1)
          slow.cancel()
          isSlow = false
        }
        reply.text += text
        if !skipping { try await take(reader.feed(text)) }
      }
    }
    if skipping {
      reply.results.append("skipped: anything you wrote after that step")
    } else {
      try await take(reader.finish())
    }
    let writing = (ContinuousClock.now - began) / .seconds(1) - latency
    speed = writing > 0.05 ? Double(written) / writing : 0
    if !thought.isEmpty { Log.shared.add(.thinking, thought) }
    Log.shared.add(.model, reply.text + String(format: "\n(first words after %.2fs, %.2fs in all)", latency, (ContinuousClock.now - began) / .seconds(1)))
    if cut { reply.text = Self.withoutRepeats(reply.text) }
    reply.results = Self.collapsed(reply.results)
    guard !reply.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw Problem("\(connection.name) sent an empty reply.")
    }
    // A model that answers in plain sentences is talking to the person.
    if reply.steps.isEmpty, reply.problems > 0, !reply.touched, reply.results.count == reply.prose, reply.text.contains(" ") {
      let words = reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
      if !words.hasPrefix("{"), !words.hasPrefix("["), reply.problems <= 3 {
        speak(words)
        reply.problems = 0
      }
    }
    return reply
  }

  /// A repeated line is kept once. A model shown its own loop tends to carry on with it.
  static func withoutRepeats(_ text: String) -> String {
    var lines: [Substring] = []
    // The last line was still being written.
    let whole = text[..<(text.lastIndex(of: "\n") ?? text.endIndex)]
    for line in whole.split(separator: "\n") where line != lines.last { lines.append(line) }
    return lines.joined(separator: "\n")
  }
  static func collapsed(_ results: [String]) -> [String] {
    var out: [(text: String, count: Int)] = []
    for result in results {
      if out.last?.text == result { out[out.count - 1].count += 1 } else { out.append((result, 1)) }
    }
    return out.map { $0.count > 1 ? "\($0.text) (\($0.count) times)" : $0.text }
  }

  /// Runs one step. Returns true when the rest of the reply should be skipped.
  private func run(_ action: Action, _ look: Look, _ reply: inout Reply, _ mine: Int) async throws -> Bool {
    let name = Self.describe(action)
    do {
      switch action {
      case .say(let text):
        speak(text)
        return false
      case .status(let text):
        status = text
        reply.announced = true
        try nameTask(text)
        return false
      case .done(let words):
        reply.done = .some(words)
        return false
      case .contextLeft:
        let total = preferences.connection?.contextWindow ?? 0
        reply.results.append("\(max(0, total - contextUsed)) of \(total) tokens are left.")
        reply.wantsAnswer = true
      case .newContext:
        startNewWindow = true
        reply.results.append("A new context window starts after this reply.")
        reply.wantsAnswer = true
      case .task(let task):
        reply.results.append(try store.perform(task))
        if case .activate(let id) = task { taskID = id }
        if case .stop(let id, _) = task, id == taskID { taskID = nil }
        reply.wantsAnswer = true
      case .files(let file):
        reply.results.append(try store.perform(file))
        reply.wantsAnswer = true
      case .history(let query):
        reply.results.append(try store.perform(query))
        reply.wantsAnswer = true
      default:
        if action.touchesMac, let picture = look.frames.last, reply.acted == nil, hands.userActed(since: picture.time) {
          throw Problem("The person used the Mac after this picture was taken, so it is out of date. Look again.")
        }
        if reply.isOutOfDate, action.usesPicture {
          throw Problem("You opened something after this picture was taken, so its positions no longer fit. Look at the new picture first, or use names.")
        }
        if case .moreText = action {
          _ = try await hands.perform(action, in: look)
          try check(mine)
          reply.acted = ProcessInfo.processInfo.systemUptime
          return false
        }
        reply.steps.append(name)
        Log.shared.add(.action, name)
        let result = try await hands.perform(action, in: look)
        try check(mine)
        if action.touchesMac || action.needsALook {
          reply.touched = true
          reply.acted = ProcessInfo.processInfo.systemUptime
        }
        switch action {
        case .open, .display: reply.isOutOfDate = true
        case .sleep: reply.wantsAnswer = true
        default: break
        }
        if case .wait = action { reply.wantsAnswer = true }
        reply.results.append("ok: \(name)\(result.isEmpty ? "" : ". \(result)")")
        if !result.isEmpty { Log.shared.add(.result, result) }
      }
      return false
    } catch let problem as Problem {
      reply.problems += 1
      reply.results.append("failed: \(name). \(problem.text)")
      Log.shared.add(.problem, "\(name): \(problem.text)")
      if action.touchesMac {
        reply.acted = ProcessInfo.processInfo.systemUptime
        reply.touched = true
        return true
      }
      return false
    }
  }

  private func nameTask(_ title: String) throws {
    if taskID == nil { taskID = try store.addTask(title, state: .active).id }
  }

  /// Starts with an empty context, carrying over the request and what has happened lately.
  private func renewWindow(_ connection: Connection) throws {
    startNewWindow = false
    let recent = turns.suffix(6).map { ($0.role == .user ? "Then: " : "You: ") + $0.text.prefix(600) }.joined(separator: "\n")
    turns = [
      Turn(role: .user, text: "This continues an earlier conversation.\nREQUEST: \(request)\n\nLATEST STEPS\n\(recent)"),
      Turn(role: .assistant, text: "status \(status.isEmpty ? "Continuing" : status)"),
    ]
    window = try store.startWindow(model: connection.name)
    contextUsed = 0
    Log.shared.add(.info, "Started a new context window")
  }

  /// One line for the log, the model and the steps shown on screen.
  static func describe(_ action: Action) -> String {
    func at(_ s: Spot) -> String {
      if let name = s.name { return "“\(name)”" }
      func n(_ v: Double, _ relative: Bool) -> String { (relative && v >= 0 ? "+" : "") + (v == v.rounded() ? String(Int(v)) : String(v)) }
      return "\(n(s.x, s.relativeX)),\(n(s.y, s.relativeY))"
    }
    func keys(_ c: Chord) -> String {
      (Chord.Modifier.allCases.filter(c.modifiers.contains).map(\.rawValue) + (c.key.isEmpty ? [] : [c.key])).joined(separator: "+")
    }
    switch action {
    case .move(let spot, _): return "move \(at(spot))"
    case .angle(let degrees): return "angle \(Int(degrees))"
    case .click(let button, let spot, let count):
      return ["click", button == .left ? "" : button.rawValue, spot.map(at) ?? "", count > 1 ? "x\(count)" : ""].filter { !$0.isEmpty }.joined(separator: " ")
    case .scroll(let dy, let dx):
      let down = dy == 0 ? "" : dy < 0 ? " down \(Int(-dy))" : " up \(Int(dy))"
      return "scroll" + down + (dx == 0 ? "" : dx < 0 ? " right \(Int(-dx))" : " left \(Int(dx))")
    case .holdButton(let button): return "drag \(button.rawValue)"
    case .drag(let start, let end): return "drag \(at(start)) to \(at(end))"
    case .confirm(let ms, let spot): return "confirm \(Int(ms)) \(at(spot))"
    case .cancelConfirm: return "confirm cancel"
    case .press(let chord): return "press \(keys(chord))"
    case .hold(let chord): return "hold \(keys(chord))"
    case .hotkey(let key): return "hotkey \(key.rawValue)"
    case .moreText(let text): return "text \(text.prefix(80))"
    case .text(let text): return "text \(text.prefix(80).replacingOccurrences(of: "\n", with: "\\n"))"
    case .release: return "release"
    case .sleep(let ms): return "sleep \(Int(ms))"
    case .wait(let time): return "wait \(time)"
    case .draw(let mark, _):
      return "draw \(mark.kind.rawValue)" + (mark.points.first?.name.map { " “\($0)”" } ?? "") + (mark.id.map { " \($0)" } ?? "")
    case .erase(let id, _): return "erase \(id)"
    case .clear: return "clear"
    case .canvas: return "canvas"
    case .ink: return "ink"
    case .open(let app): return "open \(app)"
    case .display(let number): return "display \(number)"
    default: return String(describing: action).components(separatedBy: "(").first ?? "step"
    }
  }
}
