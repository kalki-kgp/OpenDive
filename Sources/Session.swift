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
  /// What the last calls led to. Goes with the next message, also when that is a new request.
  private var answers: [ToolAnswer] = []
  /// How the conversation so far was written. Mixing both would teach the model the wrong one.
  private var style: Connection.Style?
  /// Connections whose server turned out not to take tools.
  private var refused: Set<UUID> = []
  /// What the model asked last. What the person says next is the answer.
  private var question: (text: String, isLasting: Bool)?
  /// An answer worth keeping, saved once it turned out to be useful.
  private var learned: String?
  /// What was saved earlier has been offered as the answer once in this request.
  private var hasRecalled = false
  /// Requests that were interrupted before the model said anything about them.
  private var unanswered: [String] = []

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
    (waiting, unanswered, question, learned) = ([], [], nil, nil)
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
    (answers, style, question, learned, unanswered) = ([], nil, nil, nil, [])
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
    guard var connection = preferences.connection else { throw Problem("Add a model in Settings first.") }
    if refused.contains(connection.id) { connection.style = .lines }
    let new = waiting.joined(separator: "\n")
    waiting = []
    let asked = question
    (question, hasRecalled) = (nil, false)
    request = asked.map { "\(request)\n\($0.text) \(new)" } ?? new
    // Many apps are called by an ordinary word, such as Notes or Search. A model has to be told it's an app.
    let app = AppFinder.named(new).map { "\($0.name) is an app on this Mac. To open it, use the step \"open \($0.name)\"." }
    let words = [new, app].compactMap { $0 }.joined(separator: "\n")
    learned = asked?.isLasting == true ? "- \(asked!.text) \(words.replacingOccurrences(of: "\n", with: ". "))" : nil
    let log = Log.shared
    log.startRequest()
    log.add(.user, new)
    let engine = try await makeEngine(connection)
    try check(mine)
    if window == nil { window = try store.startWindow(model: connection.name) }
    _ = try store.record(window: window!, task: taskID, role: "user", new)

    let costBefore = cost
    var message = asked.map { "YOU ASKED: \($0.text)\nTHEY ANSWERED: \(words)" } ?? "REQUEST: \(words)"
    if !unanswered.isEmpty { message = "SAID JUST BEFORE, NOT ANSWERED YET: \(unanswered.joined(separator: "\n"))\n" + message }
    unanswered.append(new)
    let kind = connection.callsTools ? Connection.Style.tools : .lines
    if let style, style != kind, !turns.isEmpty { recap(for: kind) }
    style = kind
    var acted: Double?
    var results: [String] = []
    var tried: [(picture: [UInt8], steps: [String])] = []
    /// Rounds in which nothing seemed to change.
    var still = 0
    var checking = false
    var reminders = 0
    var unread = 0
    var lastSignature: [UInt8] = []
    var lastControls = ""
    /// Said once and not kept, so it doesn't add up over a long job.
    var hint = ""

    for step in 1...max(1, preferences.maxSteps) {
      let look = try await hands.look(after: acted)
      try check(mine)
      // The same steps on the same picture will not start working on their own.
      let picture = look.frames.last?.signature ?? []
      // A word typed in a small field hardly shows in the picture, but it does in the list of controls.
      let controls = look.facts.range(of: "CONTROLS").map { String(look.facts[$0.lowerBound...]) } ?? ""
      if !results.isEmpty, Frame.change(picture, lastSignature) < 0.002, controls == lastControls { still += 1 } else { still = 0 }
      (lastSignature, lastControls) = (picture, controls)

      let reply: Reply
      do { reply = try await ask(engine, connection, look, message: message, hint: hint, mine: mine) } catch let no as ToolsRefused {
        log.add(.info, "\(connection.name) doesn't take tools, so it gets text commands instead. \(no.detail)")
        refused.insert(connection.id)
        connection.style = .lines
        if !turns.isEmpty { recap(for: .lines) }
        style = .lines
        reply = try await ask(engine, connection, look, message: message, hint: "", mine: mine)
      }
      let said = Turn(role: .assistant, text: reply.text, calls: reply.calls)
      if let id = window { _ = try? store.record(window: id, task: taskID, role: "assistant", said.plain) }
      turns.append(Turn(role: .user, text: message, answers: answers))
      turns.append(said)
      answers = reply.answers
      unanswered = []
      acted = reply.acted
      results = reply.results

      if let asks = reply.asks {
        question = asks
        return try complete(nil)
      }
      if let end = reply.done {
        if !(reply.touched && preferences.checksResult) || checking && !reply.touched {
          return try complete(end)
        }
        checking = true
      } else if let words = reply.talk {
        // Words alone end a conversation. In the middle of a job they can also mean the model forgot to go on.
        if tried.isEmpty || reminders > 0 || words.contains("?") {
          speak(words)
          return try complete(nil)
        }
        reminders += 1
        results = ["If the job is finished, call done. If not, call act with the next steps."]
      } else if !connection.callsTools, !reply.touched, !reply.wantsAnswer, reply.problems == 0 {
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
      // Whatever the reason, a model that can't make itself understood won't after ten tries either.
      unread = reply.unread > 0 && reply.steps.isEmpty && !reply.wantsAnswer && reply.done == nil ? unread + 1 : 0
      guard unread < 3 else { throw Problem("\(connection.name) wrote \(unread) replies in a row that OpenDive could not run, so it stopped. The log shows them.") }
      // Doing the same from the same screen again means going in circles, even with other steps in between.
      let before = tried.filter { $0.steps == reply.steps && Frame.change($0.picture, picture) < 0.01 }.count
      if !reply.steps.isEmpty { tried.append((picture, reply.steps)) }
      // "Never mind" is an answer too. Only one that was acted on is kept.
      if reply.touched, let fact = learned {
        learned = nil
        if (try? store.readFile("memory.md"))?.contains(fact) != true { try? store.appendFile("memory.md", fact) }
      }
      // Different steps on a still screen can be fine, for a while.
      guard still < 12, before < 3 else { throw Problem("OpenDive kept trying the same thing without getting further, so it stopped.") }

      let spent = cost - costBefore
      if preferences.costLimit > 0, spent >= preferences.costLimit {
        throw Problem("This job has cost \(spent.formatted(.currency(code: "USD").precision(.fractionLength(2)))), your limit for one job. Say “continue” to carry on.")
      }
      let notes = Self.notes(checking: reply.done != nil, still: still, circles: before, left: preferences.maxSteps - step)
      hint = connection.callsTools && reply.touched && reply.done == nil ? Self.reminder(request) : ""
      // Calls carry their own results.
      message = connection.callsTools ? ((reply.calls.isEmpty ? results : []) + notes).joined(separator: "\n") : Self.report(results, notes)
      if startNewWindow || contextUsed * 100 > connection.contextWindow * preferences.contextLimit {
        try renewWindow(connection)
      }
    }
    throw Problem("That took more than \(preferences.maxSteps) rounds, so OpenDive stopped. Say “continue” to carry on.")
  }

  static func report(_ results: [String], _ notes: [String]) -> String {
    (["RESULTS"] + (results.isEmpty ? ["(no commands were read)"] : results) + notes).joined(separator: "\n")
  }
  static func notes(checking: Bool, still: Int, circles: Int = 0, left: Int) -> [String] {
    var lines: [String] = []
    if checking { lines.append("Check the new picture, and in CONTROLS what each thing is set to now. If the request is finished, use done again. If not, carry on.") }
    if still >= 2 { lines.append("The picture looks the same as before. If it should have changed, try a different way, or ask the person.") }
    if circles > 0 {
      lines.append("You have now done exactly these steps from this same screen \(circles + 1) times, and it did not finish the job. Something in them is wrong or missing. Read the screen and do it differently.")
    }
    if left <= 5 { lines.append("Only \(left) rounds are left.") }
    return lines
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
    /// Commands or calls that could not be read at all.
    var unread = 0
    var calls: [ToolCall] = []
    var answers: [ToolAnswer] = []
    /// Plain words to the person, with no call.
    var talk: String?
    var asks: (text: String, isLasting: Bool)?
    /// Its own words for what it's doing.
    var doing = ""
    var acted: Double?
    /// An app was opened, so positions in this picture no longer mean anything.
    var isOutOfDate = false
  }

  private func ask(_ engine: any Engine, _ connection: Connection, _ look: Look, message: String, hint: String, mine: Int) async throws -> Reply {
    let size = look.frames.last?.size ?? look.space.picture
    var system = Instructions.text(for: connection, preferences, picture: size)
    let briefing = try store.briefing()
    if !briefing.isEmpty { system += "\n\nWHAT YOU KNOW\n" + briefing }
    let callsTools = connection.callsTools
    let tools = callsTools ? Tool.list(preferences) : []
    var note = [look.facts, message, hint].filter { !$0.isEmpty }.joined(separator: "\n\n")
    if look.frames.count > 1 {
      let ages = look.frames.map { String(format: "%.1fs", look.frames.last!.time - $0.time) }
      note = "The first \(look.frames.count) pictures are the screen \(ages.joined(separator: ", ")) ago, newest last.\n" + note
    }
    if !look.thumbnails.isEmpty { note = "The last \(look.thumbnails.count) small pictures are the other displays, only for looking.\n" + note }
    // Pictures go only with the newest message. Old ones are out of date, and dropping them keeps
    // the earlier text the same each time, which servers can reuse.
    let current = Turn(role: .user, text: note, pictures: look.frames.map(\.jpeg) + look.thumbnails, answers: answers)
    Log.shared.add(.request, "\(connection.name), \(look.frames.count) frames, \(turns.count / 2) earlier exchanges\n\((answers.map(\.text) + [note]).joined(separator: "\n"))")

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
    var (read, written) = (0, 0)

    var loop = LoopGuard()
    var cut = false
    var isCutOff = false
    var steps = StepReader()
    /// Where the results of the call being written begin.
    var callFrom: Int?

    func step(_ action: Action) async throws {
      if let why = loop.take(action) {
        skipping = true
        cut = true
        reply.problems += 1
        reply.results.append("stopped: \(why). Look at the picture and work out each position again.")
        Log.shared.add(.problem, "Cut the reply short: \(why)")
        return
      }
      if callsTools, reply.steps.isEmpty, action.touchesMac || action.needsALook { try announce(action, reply.doing.isEmpty ? reply.text : reply.doing) }
      skipping = try await run(action, look, &reply, mine)
    }
    func fail(_ problem: Problem) {
      reply.problems += 1
      reply.unread += 1
      reply.results.append("not understood: \(problem.text)")
      Log.shared.add(.problem, problem.text)
      // The steps after one that could not be read would start from the wrong place.
      if problem.isProse { reply.prose += 1 } else { skipping = true }
    }
    func take(_ items: [Result<Action, Problem>]) async throws {
      for item in items {
        try check(mine)
        if skipping { return }
        switch item {
        case .failure(let problem): fail(problem)
        case .success(let action): try await step(action)
        }
      }
    }
    func take(_ call: ToolCall) async throws {
      try check(mine)
      let from = callFrom ?? reply.results.count
      if steps.id == call.id || !skipping {
        do {
          let given = try Tool.Settings(call, in: tools)
          switch call.name {
          case "act":
            if let doing = given.text("doing") { reply.doing = doing }
            try await take(steps.finish(call, given.steps()))
          case "ask":
            let text = try given.needed("question")
            // Small models ask even when they've been told. Nobody should have to answer twice.
            if !hasRecalled, let known = try? store.readFile("memory.md"), !known.isEmpty {
              hasRecalled = true
              reply.results.append("They already answered this kind of question:\n\(known.prefix(2_000))\nGo on with act. Ask again only if this is about something else.")
              reply.wantsAnswer = true
              break
            }
            speak(text)
            reply.asks = (text, given.text("lasting")?.lowercased() == "yes")
          case "say": reply.talk = try given.needed("message")
          case "done":
            reply.done = .some(try given.needed("message"))
          default:
            guard let group = given.text("group").flatMap({ Tool.Group(rawValue: $0.lowercased()) }), group.isOn(preferences) else {
              throw Problem("group is one of: \(Tool.Group.allCases.filter { $0.isOn(preferences) }.map(\.rawValue).joined(separator: ", ")).")
            }
            reply.results.append("Use these as steps of act:\n" + group.steps(preferences))
            reply.wantsAnswer = true
          }
        } catch let problem as Problem { fail(problem) }
        if skipping, call.name == "act" { reply.results.append("skipped: any steps after that one") }
      } else {
        reply.results.append("skipped, because a step before it did not work")
      }
      callFrom = nil
      let text = Self.collapsed(Array(reply.results[min(from, reply.results.count)...])).joined(separator: "\n")
      reply.calls.append(call)
      reply.answers.append(ToolAnswer(id: call.id, text: text.isEmpty ? "ok" : text))
    }
    func begin() {
      guard first else { return }
      first = false
      latency = (ContinuousClock.now - began) / .seconds(1)
      slow.cancel()
      isSlow = false
    }
    stream: for try await event in engine.reply(to: EngineRequest(system: system, turns: turns + [current], tools: tools)) {
      try check(mine)
      // Leaving the loop also stops the model writing, so nothing more is paid for.
      if cut { break stream }
      switch event {
      case .thinking(let text): thought += text
      case .cutOff: isCutOff = true
      case .retry(let count, let why): Log.shared.add(.info, "Try \(count + 1): \(why)")
      case .usage(let use):
        used.input += use.input
        used.cached += use.cached
        used.output += use.output
        contextUsed = use.input + use.output
        (read, written) = (use.input, use.output)
        cost +=
          (Double(use.input - use.cached) * connection.inputPrice + Double(use.cached) * connection.cachedPrice
            + Double(use.output) * connection.outputPrice) / 1_000_000
      case .text(let text):
        begin()
        reply.text += text
        if !callsTools, !skipping { try await take(reader.feed(text)) }
      case .writing(let call):
        begin()
        // The safety rules need to see a whole text before it's typed.
        guard preferences.safety == .off, !skipping else { break }
        if reply.doing.isEmpty, let doing = Self.partlyWritten("doing", call.arguments) { reply.doing = doing }
        let ready = steps.feed(call)
        if !ready.isEmpty, callFrom == nil { callFrom = reply.results.count }
        try await take(ready)
      case .call(let call):
        begin()
        try await take(call)
      }
    }
    if callsTools {
      let words = reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
      if reply.calls.isEmpty, isCutOff {
        fail(Problem("Your reply was too long and was cut off, so nothing ran. Send at most 10 steps at a time."))
      } else if reply.calls.isEmpty, Tool.looksLikeCall(words) {
        fail(Problem("You wrote a call as ordinary text, so nothing ran. Call the tool itself."))
      } else if reply.calls.isEmpty, !words.isEmpty {
        reply.talk = words
      }
      // Cut off in the middle, so there may be steps that never came.
      if reply.calls.isEmpty, callFrom != nil { throw Problem("\(connection.name) stopped in the middle of its reply.") }
    } else if skipping {
      reply.results.append("skipped: anything you wrote after that step")
    } else {
      try await take(reader.finish())
    }
    let writing = (ContinuousClock.now - began) / .seconds(1) - latency
    speed = writing > 0.05 ? Double(written) / writing : 0
    // Some services scramble the thinking. That's one long word nobody can read.
    if thought.contains(" ") { Log.shared.add(.thinking, thought) }
    Log.shared.add(.model, Turn(role: .assistant, text: reply.text, calls: reply.calls).plain + String(format: "\n(first words after %.2fs, %.2fs in all, %d tokens read, %d written)", latency, (ContinuousClock.now - began) / .seconds(1), read, written))
    if cut {
      if callsTools { (reply.calls, reply.answers) = Self.withoutRepeats(reply.calls, reply.answers) } else { reply.text = Self.withoutRepeats(reply.text) }
    }
    reply.results = Self.collapsed(reply.results)
    guard !reply.calls.isEmpty || callsTools && isCutOff || !reply.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw Problem("\(connection.name) sent an empty reply.")
    }
    // A model that answers in plain sentences is talking to the person.
    if !callsTools, reply.steps.isEmpty, reply.problems > 0, !reply.touched, reply.results.count == reply.prose, reply.text.contains(" ") {
      let words = reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
      if !words.hasPrefix("{"), !words.hasPrefix("["), !Tool.looksLikeCall(words), reply.problems <= 3 {
        speak(words)
        (reply.problems, reply.unread) = (0, 0)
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
  /// Small models call a job done from what they tried, not from what happened. Seeing the request
  /// again beside the new picture makes them compare the two.
  static func reminder(_ request: String) -> String {
    let asked = request.count <= 600 ? "They asked: \(request)\nCompare that" : "Compare what they asked for"
    return asked + " with what is on screen now. If something is missing or wrong, fix it. If nothing is, call done."
  }
  /// The same for calls. The one kept gets the last answer, which says why it was stopped.
  static func withoutRepeats(_ calls: [ToolCall], _ answers: [ToolAnswer]) -> ([ToolCall], [ToolAnswer]) {
    var kept: (calls: [ToolCall], answers: [ToolAnswer]) = ([], [])
    for (call, answer) in zip(calls, answers) {
      if let last = kept.calls.last, last.line == call.line {
        kept.answers[kept.answers.count - 1].text = answer.text
      } else {
        kept.calls.append(call)
        kept.answers.append(answer)
      }
    }
    return kept
  }
  /// A setting that is already complete in a call that isn't.
  static func partlyWritten(_ name: String, _ json: String) -> String? {
    guard let found = json.range(of: "\"\(name)\"\\s*:\\s*\"(\\\\.|[^\"\\\\])*\"", options: .regularExpression) else { return nil }
    return (try? JSONSerialization.jsonObject(with: Data("{\(json[found])}".utf8)) as? [String: Any])?[name] as? String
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
        reply.results.append("ok: \(name)\(result.isEmpty ? "" : result.hasPrefix("(") ? " \(result)" : ". \(result)")")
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

  /// Shows what the model says it's doing, or the step itself when it says nothing.
  private func announce(_ action: Action, _ words: String) throws {
    let line = words.split(whereSeparator: \.isNewline).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
    let said = Tool.looksLikeCall(line) ? "" : String(line.prefix(60))
    let name = Self.describe(action)
    if !said.isEmpty { status = said } else if status.isEmpty { status = name.prefix(1).uppercased() + name.dropFirst() }
    try nameTask(said.isEmpty ? String(request.prefix(60)) : said)
  }
  private func nameTask(_ title: String) throws {
    if taskID == nil { taskID = try store.addTask(title, state: .active).id }
  }

  /// Starts with an empty context, carrying over the request and what has happened lately.
  private func renewWindow(_ connection: Connection) throws {
    startNewWindow = false
    recap(for: connection.callsTools ? .tools : .lines)
    window = try store.startWindow(model: connection.name)
    contextUsed = 0
    Log.shared.add(.info, "Started a new context window")
  }

  /// Replaces the conversation with a short account of it.
  private func recap(for style: Connection.Style) {
    var recent = turns.suffix(6).map { ($0.role == .user ? "Then: " : "You: ") + $0.plain.prefix(600) }
    if !answers.isEmpty { recent.append("Then: " + answers.map(\.text).joined(separator: "\n").prefix(600)) }
    let next = status.isEmpty ? "Continuing" : status
    turns = [
      Turn(role: .user, text: "This continues an earlier conversation.\nREQUEST: \(request)\n\nLATEST STEPS\n\(recent.joined(separator: "\n"))"),
      Turn(role: .assistant, text: style == .tools ? next : "status \(next)"),
    ]
    answers = []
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
      // With its place, so a picture made of many circles doesn't look like one circle again and again.
      return "draw \(mark.kind.rawValue) \(mark.points.prefix(8).map(at).joined(separator: " "))" + (mark.radius > 0 ? " \(Int(mark.radius))" : "") + (mark.id.map { " \($0)" } ?? "")
    case .erase(let id, _): return "erase \(id)"
    case .clear: return "clear"
    case .canvas(.open(let name, _)): return "canvas open \(name)"
    case .canvas(.close(let name)): return "canvas close \(name)"
    case .canvas(.list): return "canvas list"
    case .ink(.stroke(let tool, let points, _, _, _, _)): return "\(tool.rawValue) \(points.prefix(8).map(at).joined(separator: " "))"
    case .ink(.write(let text, let spot, _, _)): return "write \(at(spot)) \(text.prefix(40))"
    case .ink: return "ink"
    case .open(let app): return "open \(app)"
    case .display(let number): return "display \(number)"
    default: return String(describing: action).components(separatedBy: "(").first ?? "step"
    }
  }
}
