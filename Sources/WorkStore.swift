import Foundation

struct WorkTask: Equatable, Identifiable {
  var id: Int
  var title: String
  var state: TaskState
  var reason: StopReason?
  var created: Date
  var changed: Date
}

struct HistoryItem: Equatable, Identifiable {
  var id: Int
  var window: Int
  var task: Int?
  var role: String
  var text: String
  var time: Date
}

/// How much the model may keep. Editable in Settings.
struct MemoryLimits: Equatable {
  var notesPerTask = 20
  var wordsPerNote = 2_000
  var memoryWords = 4_000
}

/// Tasks, memory files and history, kept on this Mac in one SQLite file.
///
/// Files belong to everyone (`notes.md`) or to one task (`task3/plan.md`). `memory.md` and
/// `preferences.md` are put in front of the model at the start of every context window.
final class WorkStore: @unchecked Sendable {
  static let pinnedFiles = ["memory.md", "preferences.md"]
  private let db: Database
  private let lock = NSRecursiveLock()
  var limits = MemoryLimits()
  /// Tasks that were still running when OpenDive last stopped without quitting.
  private(set) var interrupted: [Int] = []

  static var defaultURL: URL {
    URL.applicationSupportDirectory.appending(path: "OpenDive/work.sqlite")
  }

  init(url: URL? = nil) throws {
    if let url {
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    }
    db = try Database(path: url?.path(percentEncoded: false) ?? ":memory:")
    try db.transaction {
      try db.run(
        "CREATE TABLE IF NOT EXISTS tasks(id INTEGER PRIMARY KEY AUTOINCREMENT, title TEXT NOT NULL, state TEXT NOT NULL, reason TEXT, created REAL NOT NULL, changed REAL NOT NULL)")
      try db.run(
        "CREATE TABLE IF NOT EXISTS files(task INTEGER NOT NULL, path TEXT NOT NULL, body TEXT NOT NULL, changed REAL NOT NULL, PRIMARY KEY(task,path)) WITHOUT ROWID")
      try db.run("CREATE TABLE IF NOT EXISTS windows(id INTEGER PRIMARY KEY AUTOINCREMENT, started REAL NOT NULL, model TEXT NOT NULL)")
      try db.run(
        "CREATE TABLE IF NOT EXISTS items(id INTEGER PRIMARY KEY AUTOINCREMENT, window INTEGER NOT NULL REFERENCES windows(id) ON DELETE CASCADE, task INTEGER, role TEXT NOT NULL, body TEXT NOT NULL, time REAL NOT NULL)")
      try db.run("CREATE INDEX IF NOT EXISTS items_window ON items(window, id)")
      // Anything still active here was cut off: a normal quit pauses tasks first.
      interrupted = try db.run("SELECT id FROM tasks WHERE state='active' ORDER BY id").compactMap { $0[0].int }
      try db.run("UPDATE tasks SET state='queued', reason='crashed', changed=? WHERE state='active'", [.real(now)])
    }
  }
  private var now: Double { Date().timeIntervalSince1970 }
  @discardableResult
  private func locked<T>(_ body: () throws -> T) rethrows -> T {
    lock.lock()
    defer { lock.unlock() }
    return try body()
  }

  // MARK: Tasks

  func tasks(_ state: TaskState? = nil, text: String? = nil, limit: Int = 50) throws -> [WorkTask] {
    try locked {
      var sql = "SELECT id,title,state,reason,created,changed FROM tasks WHERE 1"
      var values: [Database.Value] = []
      if let state {
        sql += " AND state=?"
        values.append(.text(state.rawValue))
      }
      if let text {
        sql += " AND title LIKE ? ESCAPE '\\'"
        values.append(.text(like(text)))
      }
      let order = "CASE state WHEN 'active' THEN 0 WHEN 'queued' THEN 1 ELSE 2 END, CASE state WHEN 'done' THEN -changed ELSE id END"
      return try db.run(sql + " ORDER BY \(order) LIMIT \(limit)", values).compactMap(Self.task)
    }
  }
  func task(_ id: Int) throws -> WorkTask {
    try locked {
      guard
        let row = try db.run("SELECT id,title,state,reason,created,changed FROM tasks WHERE id=?", [.int(id)]).first,
        let task = Self.task(row)
      else { throw Problem("There is no task \(id).") }
      return task
    }
  }
  var current: WorkTask? { (try? tasks(.active, limit: 1))?.first }

  @discardableResult
  func addTask(_ title: String, state: TaskState = .queued) throws -> WorkTask {
    let title = try Self.checked(title)
    return try locked {
      try db.transaction {
        if state == .active { try pauseActive() }
        try db.run(
          "INSERT INTO tasks(title,state,created,changed) VALUES(?,?,?,?)",
          [.text(title), .text(state.rawValue), .real(now), .real(now)])
        return try task(db.lastID)
      }
    }
  }
  func rename(_ id: Int, _ title: String) throws {
    let title = try Self.checked(title)
    try locked {
      _ = try task(id)
      try db.run("UPDATE tasks SET title=?, changed=? WHERE id=?", [.text(title), .real(now), .int(id)])
    }
  }
  /// One task is active at a time. The one it replaces goes back to the queue.
  func activate(_ id: Int) throws {
    try locked {
      try db.transaction {
        _ = try task(id)
        try pauseActive(except: id)
        try set(id, .active, nil)
      }
    }
  }
  func queue(_ id: Int) throws {
    try locked {
      _ = try task(id)
      try set(id, .queued, nil)
    }
  }
  func stop(_ id: Int, _ reason: StopReason) throws {
    try locked {
      _ = try task(id)
      try set(id, reason == .success ? .done : .queued, reason)
    }
  }
  func pauseAll(_ reason: StopReason) throws {
    try locked {
      try db.run(
        "UPDATE tasks SET state='queued', reason=?, changed=? WHERE state='active'",
        [.text(reason.rawValue), .real(now)])
    }
  }
  private func pauseActive(except id: Int = 0) throws {
    try db.run("UPDATE tasks SET state='queued', changed=? WHERE state='active' AND id<>?", [.real(now), .int(id)])
  }
  private func set(_ id: Int, _ state: TaskState, _ reason: StopReason?) throws {
    try db.run(
      "UPDATE tasks SET state=?, reason=?, changed=? WHERE id=?",
      [.text(state.rawValue), reason.map { .text($0.rawValue) } ?? .null, .real(now), .int(id)])
  }
  private static func task(_ row: [Database.Value]) -> WorkTask? {
    guard let id = row[0].int, let title = row[1].text, let state = row[2].text.flatMap(TaskState.init),
      let created = row[4].real, let changed = row[5].real
    else { return nil }
    return WorkTask(
      id: id, title: title, state: state, reason: row[3].text.flatMap(StopReason.init),
      created: Date(timeIntervalSince1970: created), changed: Date(timeIntervalSince1970: changed))
  }
  private static func checked(_ title: String) throws -> String {
    let clean = title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    guard !clean.isEmpty else { throw Problem("A task needs a title.") }
    return String(clean.prefix(120))
  }

  // MARK: Files

  struct Place: Equatable {
    var task: Int
    var path: String
    var name: String { task == 0 ? path : "task\(task)/\(path)" }
  }
  static func place(_ text: String) throws -> Place {
    var parts = text.split(separator: "/").map(String.init)
    var task = 0
    if let first = parts.first, first.hasPrefix("task"), let id = Int(first.dropFirst(4)), id > 0 {
      task = id
      parts.removeFirst()
    }
    guard !text.hasPrefix("/"), !parts.contains(".."), !parts.contains("."), parts.joined().count <= 200 else {
      throw Problem("Use a name such as notes.md or task1/notes.md.")
    }
    return Place(task: task, path: parts.joined(separator: "/"))
  }

  func listFiles(_ folder: String = "") throws -> [String] {
    let place = try Self.place(folder)
    return try locked {
      let rows = try db.run("SELECT task,path FROM files ORDER BY task,path")
      return rows.compactMap { row in
        guard let task = row[0].int, let path = row[1].text else { return nil }
        if place.task != 0, task != place.task { return nil }
        guard place.path.isEmpty || path == place.path || path.hasPrefix(place.path + "/") else { return nil }
        return Place(task: task, path: path).name
      }
    }
  }
  func readFile(_ name: String) throws -> String {
    let place = try file(name)
    return try locked {
      guard
        let text = try db.run(
          "SELECT body FROM files WHERE task=? AND path=?", [.int(place.task), .text(place.path)]).first?[0].text
      else { throw Problem("There is no file called \(name).") }
      return text
    }
  }
  func writeFile(_ name: String, _ text: String) throws {
    let place = try file(name)
    try locked {
      if place.task != 0 { _ = try task(place.task) }
      let words = text.split(whereSeparator: \.isWhitespace).count
      let allowed = place.task == 0 ? limits.memoryWords : limits.wordsPerNote
      guard words <= allowed else {
        throw Problem("\(name) would have \(words) words. The limit is \(allowed), so shorten it.")
      }
      let count = try db.run(
        "SELECT COUNT(*) FROM files WHERE task=? AND path<>?", [.int(place.task), .text(place.path)])[0][0].int ?? 0
      guard place.task == 0 || count < limits.notesPerTask else {
        throw Problem("Task \(place.task) already has \(count) files. Update one of them.")
      }
      try db.run(
        "INSERT INTO files(task,path,body,changed) VALUES(?,?,?,?) ON CONFLICT(task,path) DO UPDATE SET body=excluded.body, changed=excluded.changed",
        [.int(place.task), .text(place.path), .text(text), .real(now)])
    }
  }
  func appendFile(_ name: String, _ text: String) throws {
    try locked {
      let old = (try? readFile(name)) ?? ""
      let gap = old.isEmpty || old.hasSuffix("\n") ? "" : "\n"
      try writeFile(name, old + gap + text + (text.hasSuffix("\n") ? "" : "\n"))
    }
  }
  func deleteFile(_ name: String) throws {
    let place = try file(name)
    try locked {
      try db.run("DELETE FROM files WHERE task=? AND path=?", [.int(place.task), .text(place.path)])
      guard db.changes == 1 else { throw Problem("There is no file called \(name).") }
    }
  }
  func searchFiles(_ folder: String, _ text: String, limit: Int = 30) throws -> [String] {
    var out: [String] = []
    for name in try listFiles(folder) {
      for (i, line) in try readFile(name).components(separatedBy: "\n").enumerated()
      where line.localizedCaseInsensitiveContains(text) {
        out.append("\(name):\(i + 1): \(line.prefix(200))")
        if out.count == limit { return out }
      }
    }
    return out
  }
  /// Changes every file in the patch, or none of them.
  func patchFiles(_ text: String) throws -> [String] {
    let patch = try Patch(text)
    return try locked {
      try db.transaction {
        try patch.edits.map { edit in
          switch edit {
          case .add(let name, let body):
            guard (try? readFile(name)) == nil else { throw Problem("\(name) already exists.") }
            try writeFile(name, body)
            return "added \(name)"
          case .update(let name, let chunks):
            try writeFile(name, try Patch.apply(chunks, to: try readFile(name), name: name))
            return "updated \(name)"
          case .delete(let name):
            try deleteFile(name)
            return "deleted \(name)"
          }
        }
      }
    }
  }
  private func file(_ name: String) throws -> Place {
    let place = try Self.place(name)
    guard !place.path.isEmpty else { throw Problem("That needs a file name, such as notes.md.") }
    return place
  }

  // MARK: History

  func startWindow(model: String) throws -> Int {
    try locked {
      try db.run("INSERT INTO windows(started,model) VALUES(?,?)", [.real(now), .text(model)])
      return db.lastID
    }
  }
  @discardableResult
  func record(window: Int, task: Int?, role: String, _ text: String) throws -> Int {
    try locked {
      try db.run(
        "INSERT INTO items(window,task,role,body,time) VALUES(?,?,?,?,?)",
        [.int(window), task.map { .int($0) } ?? .null, .text(role), .text(String(text.prefix(20_000))), .real(now)])
      return db.lastID
    }
  }
  func windows(limit: Int) throws -> [(id: Int, started: Date, items: Int)] {
    try locked {
      try db.run(
        "SELECT w.id,w.started,COUNT(i.id) FROM windows w LEFT JOIN items i ON i.window=w.id GROUP BY w.id ORDER BY w.id DESC LIMIT ?",
        [.int(max(1, min(200, limit)))]
      ).map { ($0[0].int ?? 0, Date(timeIntervalSince1970: $0[1].real ?? 0), $0[2].int ?? 0) }
    }
  }
  func history(_ query: HistoryQuery) throws -> [HistoryItem] {
    try locked {
      var sql = "SELECT id,window,task,role,body,time FROM items WHERE 1"
      var values: [Database.Value] = []
      if let window = query.window {
        sql += " AND window=?"
        values.append(.int(window))
      }
      if let task = query.task {
        sql += " AND task=?"
        values.append(.int(task))
      }
      if let role = query.role {
        sql += " AND role=?"
        values.append(.text(role))
      }
      if let text = query.text {
        sql += " AND body LIKE ? ESCAPE '\\'"
        values.append(.text(like(text)))
      }
      sql += " ORDER BY id \(query.newestFirst ? "DESC" : "ASC") LIMIT \(max(1, min(200, query.limit)))"
      return try db.run(sql, values).compactMap(Self.item)
    }
  }
  func item(_ id: Int) throws -> HistoryItem {
    try locked {
      guard
        let item = try db.run("SELECT id,window,task,role,body,time FROM items WHERE id=?", [.int(id)]).first
          .flatMap(Self.item)
      else { throw Problem("There is no history item \(id).") }
      return item
    }
  }
  private static func item(_ row: [Database.Value]) -> HistoryItem? {
    guard let id = row[0].int, let window = row[1].int, let role = row[3].text, let text = row[4].text,
      let time = row[5].real
    else { return nil }
    return HistoryItem(
      id: id, window: window, task: row[2].int, role: role, text: text, time: Date(timeIntervalSince1970: time))
  }

  // MARK: Clearing

  /// Deletes shared files, finished tasks and all history. Unfinished tasks and their files stay.
  func reset() throws {
    try locked {
      try db.transaction {
        try db.run("DELETE FROM files WHERE task=0 OR task IN (SELECT id FROM tasks WHERE state='done')")
        try db.run("DELETE FROM tasks WHERE state='done'")
        try db.run("DELETE FROM items")
        try db.run("DELETE FROM windows")
      }
    }
  }
  /// Removes finished tasks and history older than the number of days kept.
  func prune(days: Int) throws {
    guard days > 0 else { return }
    let cutoff = Database.Value.real(now - Double(days) * 86_400)
    try locked {
      try db.transaction {
        try db.run(
          "DELETE FROM files WHERE task IN (SELECT id FROM tasks WHERE state='done' AND changed<?)", [cutoff])
        try db.run("DELETE FROM tasks WHERE state='done' AND changed<?", [cutoff])
        try db.run("DELETE FROM windows WHERE started<?", [cutoff])
      }
    }
  }
  private func like(_ text: String) -> String {
    "%" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%")
      .replacingOccurrences(of: "_", with: "\\_") + "%"
  }
}
