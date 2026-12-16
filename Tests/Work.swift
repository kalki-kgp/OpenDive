import Foundation

func testWork() async throws {
  let store = try WorkStore()

  // Tasks
  let first = try store.addTask("  Book   a table ", state: .active)
  expectEqual(first.title, "Book a table", "titles are tidied")
  let second = try store.addTask("Email Asha")
  try store.activate(second.id)
  expectEqual(try store.task(first.id).state, .queued, "only one task is active")
  expectEqual(store.current?.id, second.id, "current task")
  try store.stop(second.id, .success)
  expectEqual(try store.task(second.id).state, .done, "success finishes a task")
  try store.activate(first.id)
  try store.stop(first.id, .paused)
  expectEqual(try store.task(first.id).state, .queued, "a paused task can resume")
  expectEqual(try store.tasks(.done).map(\.id), [second.id], "list by state")
  expectEqual(try store.tasks(text: "100%").count, 0, "% is not a wildcard")
  expectProblem("missing task") { try store.activate(99) }
  expectProblem("empty title") { try store.addTask("  ") }

  // Files
  try store.writeFile("notes.md", "one\ntwo\nthree\n")
  try store.writeFile("task1/plan.md", "Call the place\n")
  expectEqual(try store.listFiles(), ["notes.md", "task1/plan.md"], "list files")
  expectEqual(try store.listFiles("task1"), ["task1/plan.md"], "list one task")
  try store.appendFile("notes.md", "four")
  expectEqual(try store.readFile("notes.md"), "one\ntwo\nthree\nfour\n", "append")
  expectEqual(try store.perform(.read("notes.md", offset: 1, limit: 2)), "2\ttwo\n3\tthree\n… 2 more lines", "read part")
  expectEqual(try store.searchFiles("", "THREE"), ["notes.md:3: three"], "search ignores case")
  for bad in ["/etc/hosts", "../x", "a/../b", "", "task1"] {
    expectProblem("path \(bad)") { try store.writeFile(bad, "x") }
  }
  expectProblem("file for a missing task") { try store.writeFile("task99/x.md", "x") }
  store.limits = MemoryLimits(notesPerTask: 1, wordsPerNote: 3, memoryWords: 5)
  expectProblem("too many words") { try store.writeFile("task1/plan.md", "a b c d") }
  expectProblem("too many files") { try store.writeFile("task1/other.md", "a") }
  store.limits = MemoryLimits()

  // Patches
  let patch = """
    *** Begin Patch
    *** Update File: notes.md
    @@ one
    -two
    +2
     three
    *** Add File: new.md
    +hello
    *** End Patch
    """
  expectEqual(try store.patchFiles(patch), ["updated notes.md", "added new.md"], "patch")
  expectEqual(try store.readFile("notes.md"), "one\n2\nthree\nfour\n", "patched text")
  let half = "*** Begin Patch\n*** Delete File: new.md\n*** Update File: notes.md\n-missing\n+x\n*** End Patch"
  expectProblem("bad patch") { _ = try store.patchFiles(half) }
  expectEqual(try store.readFile("new.md"), "hello\n", "a failed patch changes nothing")
  expectProblem("empty patch") { _ = try Patch("*** Begin Patch\n*** End Patch") }

  // History
  let window = try store.startWindow(model: "test")
  try store.record(window: window, task: 1, role: "user", "Find the invoice")
  try store.record(window: window, task: nil, role: "assistant", "Opened Mail")
  expectEqual(try store.history(HistoryQuery(text: "INVOICE")).count, 1, "search history")
  expectEqual(try store.history(HistoryQuery(role: "assistant")).first?.text, "Opened Mail", "filter by role")
  expectEqual(try store.history(HistoryQuery(limit: 1, newestFirst: false)).first?.role, "user", "oldest first")
  expectEqual(try store.windows(limit: 5).first?.items, 2, "window counts")

  // What the model sees first
  try store.writeFile("preferences.md", "Short answers.")
  let briefing = try store.briefing()
  expect(briefing.contains("Short answers.") && briefing.contains("Book a table"), "briefing")
  expect(!briefing.contains("Email Asha"), "finished tasks stay out of the briefing")

  // Clearing keeps unfinished work
  try store.reset()
  expectEqual(try store.tasks().map(\.id), [first.id], "reset keeps unfinished tasks")
  expectEqual(try store.listFiles(), ["task1/plan.md"], "reset keeps their files")
  expectEqual(try store.windows(limit: 5).count, 0, "reset clears history")

  // Surviving a crash
  let url = FileManager.default.temporaryDirectory.appending(path: "opendive-\(UUID().uuidString)/work.sqlite")
  defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
  do {
    let before = try WorkStore(url: url)
    try before.addTask("Long job", state: .active)
  }
  let after = try WorkStore(url: url)
  expectEqual(after.interrupted, [1], "interrupted task is found")
  expectEqual(try after.task(1).reason, .crashed, "and marked")
  try after.activate(1)
  try after.pauseAll(.quit)
  expectEqual(try WorkStore(url: url).interrupted, [], "a normal quit is not a crash")
}
