import Foundation

/// Answers with prepared events, the way a server with tool calling does.
final class ToolEngine: Engine, @unchecked Sendable {
  var replies: [[EngineEvent]]
  var requests: [EngineRequest] = []
  var refusesTools = false
  init(_ replies: [[EngineEvent]]) { self.replies = replies }
  func reply(to request: EngineRequest) -> AsyncThrowingStream<EngineEvent, Error> {
    requests.append(request)
    let refuses = refusesTools && !request.tools.isEmpty
    let events = refuses ? [] : replies.isEmpty ? [.text("Out of replies.")] : replies.removeFirst()
    return AsyncThrowingStream { out in
      for event in events { out.yield(event) }
      out.finish(throwing: refuses ? ToolsRefused(detail: "no tools here") : nil)
    }
  }
}
private var number = 0
private func call(_ name: String, _ settings: String = "{}") -> EngineEvent {
  number += 1
  return .call(ToolCall(id: "c\(number)", name: name, arguments: settings))
}

@MainActor func testTools() async throws {
  // Reading steps
  func steps(_ line: String) throws -> [Action] { try Tool.actions(line) }
  func named(_ name: String) -> Spot { Spot(x: 0, y: 0, name: name) }
  expectEqual(try steps("click Save Expense"), [.click(.left, at: named("Save Expense"), count: 1)], "a name without quotes")
  expectEqual(try steps(#"click "Save" button 512,300"#), [.click(.left, at: named("Save"), count: 1)], "a whole line from the list")
  expectEqual(try steps("click Place field 514,462"), [.click(.left, at: named("Place"), count: 1)], "the same without quotes")
  expectEqual(try steps("double_click 512, 300"), [.click(.left, at: Spot(x: 512, y: 300), count: 2)], "a position")
  expectEqual(try steps("right_click notes.txt"), [.click(.right, at: named("notes.txt"), count: 1)], "the other button")
  expectEqual(try steps("click Right"), [.click(.left, at: named("Right"), count: 1)], "a control called like a button")
  expectEqual(try steps("click Save, then close"), [.click(.left, at: named("Save, then close"), count: 1)], "a name with a comma")
  expectEqual(try steps("drag 570,684 to 604,684"), [.drag(Spot(x: 570, y: 684), to: Spot(x: 604, y: 684))], "from one place to another")
  expectEqual(try steps("drag Volume to 604,684"), [.drag(named("Volume"), to: Spot(x: 604, y: 684))], "from a name")
  expectEqual(try steps("scroll down 400"), [.scroll(dy: -400, dx: 0)], "scroll")
  expectEqual(try steps("type Blue Bottle"), [.text("Blue Bottle")], "type")
  expectEqual(try steps("press down 3").count, 3, "a key several times")
  expectEqual(try steps("press cmd+s").count, 1, "a shortcut")
  expectEqual(try steps("wait 1.5 seconds"), [.sleep(milliseconds: 1_500)], "wait counts seconds")
  expectEqual(try steps("files write memory.md\nLikes tea.\nTwo lines.\nEND"), [.files(.write("memory.md", "Likes tea.\nTwo lines."))], "text on more lines")
  expectEqual(try steps("circle 500,500,90 red").count, 1, "the steps explained later work too")
  expectProblem("made-up steps") { _ = try steps("spotlight") }
  expectEqual(Tool.lines([["click": "Save"], "type hi"]), ["click Save", "type hi"], "steps as objects")
  expectEqual(Tool.lines(#"["click Save","type hi"]"#), ["click Save", "type hi"], "a list written as text")

  expectEqual(Tool.lines("click 49,17, wait 2"), ["click 49,17", "wait 2"], "steps with commas between them")
  expectEqual(Tool.lines(["type Milk, open question"]), ["type Milk, open question"], "but a step in a list stays whole")
  let apps = [AppFinder.Found(name: "Search", url: URL(filePath: "/Search.app"))]
  expect(AppFinder.named("search.", in: apps) != nil && AppFinder.named("search for tea", in: apps) == nil, "an answer that is an app's name")

  // What was wrong is said exactly. These are the calls from a real session that failed.
  let tools = Tool.list(Preferences())
  func why(_ name: String, _ settings: String) -> String {
    do {
      _ = try Tool.Settings(ToolCall(id: "1", name: name, arguments: settings), in: tools)
      return ""
    } catch { return error.localizedDescription }
  }
  expectEqual(
    why("canvas", #"{"on":1,"title":"Cat Drawing"}"#),
    "There is no tool “canvas”. There are: act, ask, say, done, more_steps. Everything on the Mac is a step of act.", "made-up tools")
  expectEqual(why("ask", #"{"text":"Which?"}"#), "ask has no setting “text”. It takes question, lasting.", "made-up settings")
  expect(why("act", #"{"steps":["click Sa"#).contains("cut off"), "half a call")
  for text in ["status Opening<tool_call>\n<function=open>", "<|tool_calls_section_begin|>", "<｜tool▁calls▁begin｜>", #"{"name": "open", "arguments": {}}"#] {
    expect(Tool.looksLikeCall(text), "a call written as text: \(text.prefix(20))")
  }
  expect(!Tool.looksLikeCall("Use the function keys, 3 < 5.") && !Tool.looksLikeCall("The tool is <b>bold</b>"), "but not ordinary words")

  // Little to read
  expectEqual(tools.count, 5, "five tools, always")
  expectEqual((try JSONSerialization.jsonObject(with: Data(Tool.json(tools).utf8)) as? [Any])?.count, 5, "described as real JSON")
  expectEqual(Tool.json(tools), Tool.json(Tool.list(Preferences())), "in the same order each time")
  var fewer = Preferences()
  fewer.disabledTools = ["tasks", "drawing", "ink"]
  let left = Tool.json(Tool.list(fewer))
  expect(!left.contains("drawing") && !left.contains("lasting") && left.contains("mac"), "nothing about what is turned off in Settings")
  var connection = Connection(name: "Test", url: "https://example.test/v1", model: "m")
  func told() -> Int { Instructions.text(for: connection, Preferences(), picture: CGSize(width: 1280, height: 800)).count }
  let short = told() + Tool.json(tools).count
  connection.style = .lines
  expect(short * 3 < told() * 2, "instructions and tools together are at least a third shorter than the text commands: \(short) and \(told())")
  connection.style = .tools

  // Steps run while the call is still being written
  var reader = StepReader()
  func feed(_ json: String) -> [Action] { reader.feed(ToolCall(id: "a", name: "act", arguments: json)).compactMap { try? $0.get() } }
  expectEqual(feed(#"{"doing":"Writing","steps":["click Na"#), [], "not half a step")
  expectEqual(feed(#"{"doing":"Writing","steps":["click Name","type Tea is a warm \"old\" dri"#), [.click(.left, at: named("Name"), count: 1), .text("Tea is a warm \"old\"")], "a step, and whole words")
  let whole = #"{"doing":"Writing","steps":["click Name","type Tea is a warm \"old\" drink.","press return"]}"#
  expectEqual(feed(whole), [.moreText(" drink."), .press(Chord(key: "return"))], "then the rest, each once")
  let list = ["click Name", "type Tea is a warm \"old\" drink.", "press return"]
  expect(reader.finish(ToolCall(id: "a", name: "act", arguments: whole), list).isEmpty, "and nothing twice")
  expectEqual(reader.finish(ToolCall(id: "b", name: "act", arguments: whole), list).count, 3, "a call that comes all at once")
  expectEqual(Session.partlyWritten("doing", #"{"doing":"Saving \"A\"","ste"#), "Saving \"A\"", "what it's doing is known early")

  // Putting calls back together
  func read(_ pieces: [String]) throws -> [ToolCall] {
    var reader = CallReader()
    var events: [EngineEvent] = []
    for piece in pieces { events += reader.feed(try JSONSerialization.jsonObject(with: Data(piece.utf8)) as! [String: Any]) }
    return (events + reader.finish()).compactMap { if case .call(let call) = $0 { call } else { nil } }
  }
  expectEqual(
    try read([
      #"{"index":0,"id":"a","function":{"name":"open"}}"#, #"{"index":0,"function":{"arguments":"{\"app\": \""}}"#, #"{"index":0,"function":{"arguments":"Notes\"}"}}"#,
      #"{"index":1,"id":"b","function":{"name":"release","arguments":""}}"#,
    ]), [ToolCall(id: "a", name: "open", arguments: #"{"app": "Notes"}"#), ToolCall(id: "b", name: "release", arguments: "{}")], "a few letters at a time")
  expectEqual(
    try read([#"{"id":"a","function":{"name":"open","arguments":"{\"app\":\"A\"}"}}"#, #"{"id":"b","function":{"name":"open","arguments":{"app":"B"}}}"#]).map(\.arguments),
    [#"{"app":"A"}"#, #"{"app":"B"}"#], "whole calls without numbers")
  var thought = ThoughtFilter()
  expectEqual(["Opening", " it. </th", "ink>", "a < b"].map { thought.feed($0) }.joined() + thought.finish(), "Opening it. a < b", "no leftover thinking tag")

  // What is sent
  let engine = try ChatEngine(connection, session: FakeServer.session([]))
  let turns = [
    Turn(role: .user, text: "REQUEST: hi"), Turn(role: .assistant, text: "Opening", calls: [ToolCall(id: "a", name: "open", arguments: #"{"app":"Notes"}"#)]),
    Turn(role: .user, text: "", pictures: [Data([1])], answers: [ToolAnswer(id: "a", text: "ok")]),
  ]
  let sent = try JSONSerialization.jsonObject(with: engine.data(EngineRequest(system: "s", turns: turns, tools: tools))) as? [String: Any]
  let messages = sent?["messages"] as? [[String: Any]]
  expectEqual(messages?.map { $0["role"] as? String }, ["system", "user", "assistant", "tool", "user"], "each call is followed by its result")
  expectEqual((sent?["tools"] as? [Any])?.count, tools.count, "with the tools")
  let plain = engine.body(EngineRequest(system: "s", turns: turns))["messages"] as? [[String: Any]]
  expectEqual(plain?.count, 4, "and as text where there are none")
  expect(ChatEngine.refusesTools(400, "This model does not support tools") && !ChatEngine.refusesTools(400, "context too long") && !ChatEngine.refusesTools(401, "tool"), "a server without tools")

  // Whole jobs
  func make(_ replies: [[EngineEvent]]) throws -> (Session, ToolEngine, FakeHands) {
    var preferences = Preferences()
    preferences.connections = [Connection(name: "Fake", contextWindow: 100_000)]
    let engine = ToolEngine(replies)
    let hands = FakeHands()
    return (Session(preferences, store: try WorkStore(), hands: hands, engine: { _ in engine }), engine, hands)
  }
  func act(_ doing: String, _ steps: String...) -> EngineEvent {
    call("act", String(decoding: try! JSONSerialization.data(withJSONObject: ["doing": doing, "steps": steps]), as: UTF8.self))
  }
  var (session, fake, hands) = try make([
    [act("Saving the note", "press cmd+a", "type Milk", "press cmd+s")], [call("done", #"{"message":"It's saved."}"#)],
  ])
  session.submit("Replace it with Milk and save")
  await session.finish()
  expectEqual(hands.done.count, 3, "every step in a call runs")
  expectEqual(session.answer, "It's saved.", "then it says so")
  expectEqual(try session.store.tasks(.done).map(\.title), ["Saving the note"], "and the task is finished")
  expectEqual(fake.requests[1].turns.last?.answers.map(\.text), ["ok: press cmd+a\nok: text Milk\nok: press cmd+s"], "the call gets its results")

  let last = fake.requests[1].turns
  expect(last.last!.text.contains("call done") && !last.dropLast().contains { $0.text.contains("call done") }, "reminded to finish, without keeping the reminder")

  // It asks once, then knows
  (session, fake, hands) = try make([
    [call("ask", #"{"question":"Which browser do you use?","lasting":"yes"}"#)], [act("Opening Search", "open Search")],
    [call("done", #"{"message":"Search is open."}"#)], [call("say", #"{"message":"Hi!"}"#)],
  ])
  session.submit("Open my default browser")
  await session.finish()
  expectEqual(session.answer, "Which browser do you use?", "asks")
  expectEqual(fake.requests.count, 1, "and waits")
  session.submit("Search")
  await session.finish()
  expect(fake.requests[1].turns.last!.text.contains("YOU ASKED: Which browser do you use?\nTHEY ANSWERED: Search"), "gets the answer with its question")
  expectEqual(fake.requests[1].turns.last?.answers.count, 1, "the question's call is answered too")
  expectEqual(hands.done, [.open("Search")], "then does it")
  session.newConversation()
  session.submit("hi")
  await session.finish()
  expect(fake.requests[3].system.contains("Which browser do you use? Search"), "and knows it in the next conversation")
  expectEqual(session.answer, "Hi!", "talks")
  fake.replies = [
    [call("ask", #"{"question":"Which browser?","lasting":"yes"}"#)], [act("Opening Search", "open Search")], [call("done", #"{"message":"Open."}"#)],
    [call("ask", #"{"question":"What is his name?","lasting":"no"}"#)], [call("ask", #"{"question":"What is his name?","lasting":"no"}"#)],
  ]
  session.submit("Open my browser")
  await session.finish()
  expect(fake.requests[5].turns.last!.answers[0].text.contains("Which browser do you use? Search"), "asked again, it's told what was said before")
  expect(session.answer == "Open." && hands.done.count == 2, "and nobody has to answer twice")
  session.submit("Message my brother")
  await session.finish()
  expectEqual(session.answer, "What is his name?", "a question about something else still reaches the person")

  (session, fake, hands) = try make([
    [call("ask", #"{"question":"Which browser do you use?","lasting":"yes"}"#)], [call("say", #"{"message":"All right."}"#)], [call("say", #"{"message":"Hi!"}"#)],
  ])
  session.submit("Open my default browser")
  await session.finish()
  session.submit("never mind")
  await session.finish()
  expect((try? session.store.readFile("memory.md"))?.contains("never mind") != true, "an answer that led to nothing isn't kept")
  (session, fake, hands) = try make([
    [act("Drawing", "circle 100,100,90 red", "circle 300,100,90 red", "circle 500,100,90 red", "circle 600,100,90 red", "circle 700,100,90 red", "pen red 3 1,1 2,2", "pen red 3 3,3 4,4")],
    [call("done", #"{"message":"There."}"#)],
  ])
  session.submit("draw")
  await session.finish()
  expectEqual(hands.done.count, 7, "many shapes aren't a loop")

  // Talking, and forgetting to go on
  (session, fake, hands) = try make([[.text("Hello! What can I do?")], [call("done", #"{"message":"Ok."}"#)]])
  session.submit("hello")
  await session.finish()
  expect(session.answer == "Hello! What can I do?" && fake.requests.count == 1, "plain words are an answer")
  session.submit("open Notes")
  await session.finish()
  expect(fake.requests[1].turns.last!.text.contains("REQUEST: open Notes"), "and a friendly question doesn't turn the next request into an answer")
  (session, fake, hands) = try make([
    [act("Clicking", "click 1,1")], [.text("Now I'll save it.")], [act("Saving", "press cmd+s")], [call("done", #"{"message":"Saved."}"#)],
  ])
  session.submit("click and save")
  await session.finish()
  expect(hands.done.count == 2 && session.answer == "Saved.", "announcing a step in the middle of a job isn't the end of it")

  // Steps for some jobs only
  (session, fake, hands) = try make([
    [call("more_steps", #"{"group":"drawing"}"#)], [act("Drawing", "circle 500,500,90 red")], [call("done", #"{"message":"There."}"#)],
  ])
  session.submit("draw a circle")
  await session.finish()
  expect(!fake.requests[0].system.contains("polyline") && fake.requests[1].turns.last!.answers[0].text.contains("polyline"), "explained when asked for")
  expectEqual(hands.done.count, 1, "and used")

  // Small changes are changes. A word in a field hardly shows in the picture.
  (session, fake, hands) = try make((1...8).map { [act("Typing", "type word\($0)")] } + [[call("done", #"{"message":"Typed."}"#)]])
  hands.still = true
  session.submit("type eight words")
  await session.finish()
  expect(session.problem == nil && hands.done.count == 8, "different steps on a screen that looks still are not a loop")

  // Never understood
  let wrong: [EngineEvent] = [.text("Drawing a cat<tool_call>\n<function=canvas>\n<parameter=on>\n1\n</parameter>")]
  (session, fake, hands) = try make(Array(repeating: wrong, count: 9))
  var said: [String] = []
  session.onSay = { said.append($0) }
  session.submit("draw a cat")
  await session.finish()
  expectEqual(fake.requests.count, 3, "stops after three replies that can't run")
  expect(session.problem?.contains("could not run") == true && said.isEmpty, "says why, and never reads the call aloud")
  expect(fake.requests[1].turns.last!.text.contains("Call the tool itself"), "after telling the model")
  (session, fake, hands) = try make([[act("Clicking", "click 1,1", "jump 3", "click 2,2")], [call("done", #"{"message":"Ok."}"#)]])
  session.submit("click")
  await session.finish()
  expectEqual(hands.done.count, 1, "steps after a wrong one don't run")
  expectEqual(fake.requests[1].turns.last!.answers[0].text, "ok: click 1,1\nnot understood: “jump 3” is not a step.\nskipped: any steps after that one", "and the model is told which")

  (session, fake, hands) = try make([[.cutOff], [act("Drawing", "circle 500,500,90 red")], [call("done", #"{"message":"There."}"#)]])
  session.submit("draw a cat")
  await session.finish()
  expect(hands.done.count == 1 && fake.requests[1].turns.last!.text.contains("at most 10 steps"), "a reply that was cut off is tried again, shorter")

  // A server without tools
  (session, fake, hands) = try make([[.text("press cmd+s\n")], [.text("done Saved.")]])
  fake.refusesTools = true
  session.submit("save")
  await session.finish()
  expectEqual(hands.done.count, 1, "falls back to text commands")
  expect(fake.requests.count == 3 && fake.requests[1].system.contains("one per line"), "with the right instructions")

  // A request that came before the model could answer the last one
  (session, fake, hands) = try make([[.text("I'm OpenDive.")]])
  session.submit("who are you?")
  session.submit("and what can you do?")
  await session.finish()
  expect(fake.requests.last!.turns.last!.text.contains("what can you do?"), "the new one is there")
  var speech = SpeechRequest()
  speech.hear(".", final: true, at: 1)
  expectEqual(speech.finished(at: 9, pause: 0.8), nil, "a lone full stop is not a request")
  speech.hear("hello", final: true, at: 10)
  expectEqual(speech.finished(at: 12, pause: 0.8), "hello", "and leaves nothing behind")
}
