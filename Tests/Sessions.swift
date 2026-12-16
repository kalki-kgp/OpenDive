import Foundation

/// Answers with prepared replies and remembers what it was asked.
final class FakeEngine: Engine, @unchecked Sendable {
  var replies: [String]
  var requests: [EngineRequest] = []
  var delay = 0.0
  init(_ replies: [String]) { self.replies = replies }
  func reply(to request: EngineRequest) -> AsyncThrowingStream<EngineEvent, Error> {
    requests.append(request)
    let text = replies.isEmpty ? "done Out of replies." : replies.removeFirst()
    return AsyncThrowingStream { out in
      let work = Task {
        for piece in text.split(separator: "", omittingEmptySubsequences: false).chunks(7) {
          if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
          if Task.isCancelled { break }
          out.yield(.text(piece))
        }
        out.yield(.usage(TokenUse(input: 1_000, cached: 400, output: 100)))
        out.finish()
      }
      out.onTermination = { _ in work.cancel() }
    }
  }
}
extension Array where Element == Substring {
  func chunks(_ size: Int) -> [String] {
    stride(from: 0, to: count, by: size).map { self[$0..<Swift.min($0 + size, count)].joined() }
  }
}

@MainActor final class FakeHands: Hands {
  var done: [Action] = []
  var looks = 0
  var still = false
  /// The screen comes back to the same picture after this many looks.
  var cycle = 0
  var acted = false
  var letGos = 0
  var fails: Set<String> = []
  var slow = 0.0
  func look(after time: Double?) async throws -> Look {
    looks += 1
    let signature = [UInt8](repeating: still ? 9 : UInt8((cycle > 0 ? looks % cycle : looks) * 20 % 250), count: 50)
    let frame = Frame(id: looks, time: Double(looks), jpeg: Data([1]), size: CGSize(width: 1280, height: 800), signature: signature)
    return Look(
      frames: [frame],
      space: PictureSpace(display: CGRect(x: 0, y: 0, width: 1280, height: 800), picture: frame.size, coordinates: .thousand),
      facts: "In front: Notes")
  }
  func perform(_ action: Action, in look: Look) async throws -> String {
    if slow > 0 { try await Task.sleep(for: .seconds(slow)) }
    if fails.contains(Session.describe(action)) { throw Problem("It did not work.") }
    done.append(action)
    return ""
  }
  func userActed(since time: Double) -> Bool { acted }
  func letGo() async { letGos += 1 }
}

@MainActor func testSessions() async throws {
  func make(_ replies: [String], _ change: (inout Preferences) -> Void = { _ in }) throws -> (Session, FakeEngine, FakeHands) {
    var preferences = Preferences()
    preferences.connections = [Connection(name: "Fake", style: .lines, contextWindow: 100_000, inputPrice: 1, cachedPrice: 0.1, outputPrice: 2)]
    change(&preferences)
    let engine = FakeEngine(replies)
    let hands = FakeHands()
    return (Session(preferences, store: try WorkStore(), hands: hands, engine: { _ in engine }), engine, hands)
  }

  // Several steps in one reply, then a check, then done
  var (session, engine, hands) = try make([
    "status Saving the note\npress cmd+a\ntext Milk\npress cmd+s\ndone Saved.", "done It's saved.",
  ])
  var said: [String] = []
  session.onSay = { said.append($0) }
  session.submit("Replace it with Milk and save")
  expectEqual(session.state, .working, "starts at once")
  await session.finish()
  expectEqual(hands.done.count, 3, "every step in the reply runs")
  expectEqual(engine.requests.count, 2, "one more look before it says done")
  expectEqual(said, ["It's saved."], "then it says so once")
  expectEqual(session.state, .idle, "and stops")
  expect(hands.letGos > 0, "everything is let go")
  expectEqual(try session.store.tasks(.done).map(\.title), ["Saving the note"], "the task is kept and finished")
  expect(engine.requests[1].turns.last!.text.contains("ok: press cmd+s"), "the model hears what happened")
  expect(engine.requests[1].turns.dropLast().allSatisfy { $0.pictures.isEmpty }, "old pictures are not sent again")
  expectEqual(engine.requests[1].turns.last?.pictures.count, 1, "the new one is")
  expect(abs(session.cost - 2 * (600 + 40 + 200) / 1_000_000.0) < 1e-9, "cost")

  // Talking
  (session, engine, hands) = try make(["say Hi! What can I do?"])
  session.submit("hello")
  await session.finish()
  expectEqual(session.answer, "Hi! What can I do?", "answers")
  expectEqual(engine.requests.count, 1, "in one request")
  expect(try session.store.tasks().isEmpty, "talking is not a task")
  (session, engine, hands) = try make(["Hello there, how are you?"])
  session.submit("hello")
  await session.finish()
  expectEqual(session.answer, "Hello there, how are you?", "plain sentences are an answer too")

  // A step that fails stops the ones after it
  (session, engine, hands) = try make(["click 1,1\nclick 2,2\nclick 3,3", "done Finished."])
  hands.fails = ["click 2,2"]
  session.submit("click three things")
  await session.finish()
  expectEqual(hands.done.count, 1, "later steps are skipped")
  let report = engine.requests[1].turns.last!.text
  expect(report.contains("failed: click 2,2. It did not work.") && report.contains("skipped"), "and the model is told")

  // The user takes over
  (session, engine, hands) = try make(["click 1,1", "done Ok."])
  hands.acted = true
  session.submit("click it")
  await session.finish()
  expect(hands.done.isEmpty && engine.requests[1].turns.last!.text.contains("out of date"), "no click on an old picture")

  // Changing course
  (session, engine, hands) = try make(["click 1,1\nclick 2,2\nclick 3,3\nclick 4,4", "click 9,9", "done Ok."])
  hands.slow = 0.05
  session.submit("click the first four")
  try await Task.sleep(for: .milliseconds(80))
  session.submit("no, the last one")
  await session.finish()
  expect(hands.done.count < 5 && hands.done.last == .click(.left, at: Spot(x: 9, y: 9), count: 1), "old steps are dropped")
  expect(engine.requests.last!.turns.contains { $0.text.contains("no, the last one") }, "the new request is followed")

  // Stopping
  (session, engine, hands) = try make(["status Counting\nclick 1,1\nclick 2,2\nclick 3,3"])
  hands.slow = 0.05
  session.submit("go")
  try await Task.sleep(for: .milliseconds(70))
  session.stop()
  let count = hands.done.count
  try await Task.sleep(for: .milliseconds(200))
  expectEqual(hands.done.count, count, "nothing runs after stop")
  expectEqual(session.state, .idle, "stopped")
  expectEqual(try session.store.tasks(.queued).first?.reason, .paused, "the task can be picked up again")

  // Never going round in circles
  (session, engine, hands) = try make(Array(repeating: "click 5,5", count: 40))
  hands.still = true
  session.submit("click until it works")
  await session.finish()
  expect(session.problem?.contains("without getting further") == true && engine.requests.count < 8, "stops when nothing changes")
  (session, engine, hands) = try make((0..<40).map { $0 % 2 == 0 ? "click 1,1" : "click 2,2" })
  hands.cycle = 2
  session.submit("go back and forth")
  await session.finish()
  expect(session.problem?.contains("without getting further") == true && engine.requests.count <= 9, "notices going in circles")
  expect(engine.requests.contains { $0.turns.last!.text.contains("do it differently") }, "after telling the model")
  (session, engine, hands) = try make(Array(repeating: "click 5,5", count: 40)) { $0.maxSteps = 4 }
  session.submit("click forever")
  await session.finish()
  expect(engine.requests.count == 4 || session.problem != nil, "a limit on rounds")

  // A model that gets stuck repeating itself inside one reply
  (session, engine, hands) = try make([Array(repeating: "click 240,700", count: 200).joined(separator: "\n"), "done Ok."])
  session.submit("press the button")
  await session.finish()
  expectEqual(hands.done.count, 4, "a loop is cut short")
  expect(engine.requests[1].turns.last!.text.contains("again and again"), "the model is told why")
  expectEqual(engine.requests[1].turns[1].text.components(separatedBy: "click").count - 1, 1, "and doesn't see its loop again")
  (session, engine, hands) = try make(["click 1,1\n" + Array(repeating: "press down", count: 12).joined(separator: "\n"), "done Ok."])
  session.submit("go down twelve")
  await session.finish()
  expectEqual(hands.done.count, 13, "pressing an arrow key often is fine")
  expect(engine.requests[1].turns.last!.text.contains("ok: press down (12 times)"), "repeats are reported once")

  (session, engine, hands) = try make(["press cmd+a\nclick button\ntext 360", "done Ok."])
  session.submit("type 360")
  await session.finish()
  expectEqual(hands.done.count, 1, "steps after a command that can't be read don't run")
  (session, engine, hands) = try make(Array(repeating: "click 1,1\ndone Ok.", count: 9)) { $0.costLimit = 0.002 }
  session.submit("something expensive")
  await session.finish()
  expect(session.problem?.contains("your limit for one job") == true, "stops at the spending limit")

  (session, engine, hands) = try make([Array(repeating: "click 1,1\nclick 2,2\nclick 3,3", count: 20).joined(separator: "\n"), "done Ok."])
  session.submit("click around")
  await session.finish()
  expectEqual(hands.done.count, 8, "a longer loop is cut short too")
  (session, engine, hands) = try make(["open Notes\nclick \"New Note\"\nclick 500,500\ntext hi", "done Ok."])
  session.submit("new note")
  await session.finish()
  expectEqual(hands.done.count, 2, "after opening an app, names work but old positions don't")

  (session, engine, hands) = try make(["status Moving the slider\nsay Let me check it first.", "click 1,1\ndone Moved.", "done Moved."])
  session.submit("move the slider")
  await session.finish()
  expectEqual(hands.done.count, 1, "announcing a step isn't doing it")
  expectEqual(session.answer, "Moved.", "so it's reminded once")
  (session, engine, hands) = try make(Array(repeating: "status Opening the window", count: 9))
  session.submit("open the window")
  await session.finish()
  expectEqual(engine.requests.count, 3, "two reminders are enough")
  expect(session.problem?.contains("did nothing more") == true && session.answer.isEmpty, "and it never says Done")
  (session, engine, hands) = try make(["status Looking\nsay Which one do you mean?", "done Wrong."])
  session.submit("open the file")
  await session.finish()
  expectEqual(engine.requests.count, 1, "a question waits for the person")

  // Drawing is checked like any other change
  (session, engine, hands) = try make(["circle 1,1,5 red\ndone Circled.", "done Circled it."])
  session.submit("circle the clock")
  await session.finish()
  expectEqual(engine.requests.count, 2, "looks at what it drew")

  // Files and memory
  (session, engine, hands) = try make([
    "files write preferences.md\nUse metric units.\nEND\nsay I'll remember that.", "done I'll remember that.",
  ])
  session.submit("remember I like metric units")
  await session.finish()
  expectEqual(try session.store.readFile("preferences.md"), "Use metric units.", "remembers")
  session.submit("hi")
  await session.finish()
  expect(engine.requests.last!.system.contains("Use metric units."), "and is told next time")

  // A full context starts over without losing the request
  (session, engine, hands) = try make(["click 1,1", "click 2,2", "done Ok."]) { $0.connections[0].contextWindow = 1_000 }
  session.submit("a long job")
  await session.finish()
  expect(engine.requests[1].turns.count <= 3 && engine.requests[1].turns[0].text.contains("a long job"), "new context window")

  // Speaking
  var speech = SpeechRequest()
  speech.hear("open", final: false, at: 1)
  speech.hear("open notes", final: true, at: 1.4)
  expectEqual(speech.finished(at: 1.8, pause: 0.8), nil, "still within the pause")
  speech.hear("and write milk", final: true, at: 2)
  expectEqual(speech.finished(at: 2.9, pause: 0.8), "open notes and write milk", "one request from two phrases")
  expectEqual(speech.text, "", "then it starts over")
  expect(SpeechRequest.control("Okay, stop.") == .stop && SpeechRequest.control("stop the music") == nil, "stop means OpenDive only on its own")
  expect(SpeechRequest.isEcho("the note is saved", of: "The note is saved now."), "hears itself")
  expect(!SpeechRequest.isEcho("open my email please", of: "The note is saved now."), "but not the user")

  // What the Mac plays
  let sound = MacSound()
  sound.heard("an old remark", final: true, at: 10)
  sound.heard("the meeting is", final: false, at: 100)
  sound.heard("The meeting is at four.", final: true, at: 101)
  sound.heard("bring the", final: false, at: 103)
  expectEqual(sound.recent(60, now: 104), "The meeting is at four. bring the", "only the last minute, with words still being said")

  // Safety rules
  func risk(_ line: String, _ target: RiskRules.Target? = nil) throws -> String? { RiskRules.reason(try ActionParser.parse(line), target: target) }
  expect(try risk("click 1,1", .init(label: "Delete", app: "Finder")) != nil, "delete button")
  expect(try risk("click 1,1", .init(label: "Open")) == nil, "open button")
  expect(try risk("click 1,1", .init(label: "How to delete a file from your Mac without losing anything")) == nil, "a link about deleting")
  expect(try risk("text rm -rf ~/Documents") != nil, "dangerous command")
  expect(try risk("text I will pay rent") == nil, "ordinary text")
  expect(try risk("text hunter2", .init(isPassword: true)) != nil, "password field")
  expectEqual(SafetyReview.verdict("ALLOW"), nil, "allowed")
  expectEqual(SafetyReview.verdict("BLOCK: not asked for"), "not asked for", "blocked")
  expect(SafetyReview.verdict("hmm") != nil, "unclear means blocked")

  // Settings survive new versions
  let old = #"{"maxSteps":12,"voice":"broken","topOffset":30,"video":{"width":960},"connections":[{"id":"\#(UUID())","name":"Mine","key":{"keychain":{"_0":"item"}}},{"name":7}]}"#
  let read = Preferences.read(Data(old.utf8))
  expect(read.maxSteps == 12 && read.topOffset == 30 && read.voice == VoiceSettings(), "one bad setting doesn't lose the rest")
  expect(read.video.width == 960 && read.video.listsControls, "a new setting in a group keeps the group")
  expect(read.connections.map(\.name) == ["Mine"] && read.connections.first?.key == .keychain("item"), "connections are kept")
  expectEqual(Preferences.read(try JSONEncoder().encode(read)), read, "saving and reading gives the same settings")
}
