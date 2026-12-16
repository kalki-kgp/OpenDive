import Foundation

/// Runs the task, file and history commands and words the answer for the model.
extension WorkStore {
  func perform(_ action: TaskAction) throws -> String {
    switch action {
    case .new(let title):
      let task = try addTask(title)
      return "Added task \(task.id): \(task.title)"
    case .title(let id, let title):
      try rename(id, title)
      return "Task \(id) is now “\(try task(id).title)”."
    case .activate(let id):
      try activate(id)
      return "Task \(id) is now active. Continue with it."
    case .queue(let id):
      try queue(id)
      return "Task \(id) is queued."
    case .stop(let id, let reason):
      guard reason == .success || reason == .paused else { throw Problem("A task stops with success or paused.") }
      try stop(id, reason)
      return reason == .success ? "Task \(id) is done." : "Task \(id) is paused."
    case .list(let state, let text):
      let found = try tasks(state, text: text)
      return found.isEmpty ? "No tasks." : found.map(Self.line).joined(separator: "\n")
    case .show(let id):
      let files = try listFiles("task\(id)")
      return ([Self.line(try task(id))] + (files.isEmpty ? ["No files."] : files)).joined(separator: "\n")
    }
  }

  func perform(_ action: FileAction) throws -> String {
    switch action {
    case .list(let folder):
      let names = try listFiles(folder)
      return names.isEmpty ? "No files." : names.joined(separator: "\n")
    case .write(let name, let text):
      try writeFile(name, text)
      return "Saved \(name)."
    case .append(let name, let text):
      try appendFile(name, text)
      return "Added to \(name)."
    case .read(let name, let offset, let limit):
      let lines = try readFile(name).components(separatedBy: "\n")
      let part = lines.dropFirst(offset).prefix(limit ?? 400)
      guard !part.isEmpty else { return "\(name) has \(lines.count) lines." }
      let left = lines.count - offset - part.count
      return part.enumerated().map { "\(offset + $0.offset + 1)\t\($0.element)" }.joined(separator: "\n")
        + (left > 0 ? "\n… \(left) more lines" : "")
    case .search(let folder, let text):
      let found = try searchFiles(folder, text)
      return found.isEmpty ? "Nothing found for “\(text)”." : found.joined(separator: "\n")
    case .patch(let text): return try patchFiles(text).joined(separator: "\n")
    }
  }

  func perform(_ action: HistoryAction) throws -> String {
    switch action {
    case .windows(let limit):
      let found = try windows(limit: limit)
      return found.isEmpty
        ? "No history yet."
        : found.map { "window \($0.id), \(Self.stamp($0.started)), \($0.items) items" }.joined(separator: "\n")
    case .items(let query):
      let found = try history(query)
      return found.isEmpty
        ? "Nothing found."
        : found.map {
          "\($0.id) [\($0.role)\($0.task.map { ", task \($0)" } ?? "")] \(Self.stamp($0.time)): \(Self.preview($0.text))"
        }.joined(separator: "\n")
    case .item(let id):
      let found = try item(id)
      return "\(found.id) [\(found.role)] \(Self.stamp(found.time))\n\(found.text.prefix(8_000))"
    }
  }

  /// What the model is given at the start of a context window.
  func briefing() throws -> String {
    var parts: [String] = []
    for name in Self.pinnedFiles {
      if let text = try? readFile(name), !text.isEmpty { parts.append("## \(name)\n\(text)") }
    }
    let open = try tasks().filter { $0.state != .done }
    if !open.isEmpty {
      parts.append("## Unfinished tasks\n" + open.map(Self.line).joined(separator: "\n"))
      if let active = open.first(where: { $0.state == .active }) {
        let files = try listFiles("task\(active.id)")
        if !files.isEmpty { parts.append("## Files for task \(active.id)\n" + files.joined(separator: "\n")) }
      }
    }
    return parts.joined(separator: "\n\n")
  }

  private static func line(_ task: WorkTask) -> String {
    let why: String
    switch task.reason {
    case .paused: why = ", paused"
    case .quit: why = ", paused because OpenDive quit. Resume only if the user asks"
    case .crashed: why = ", paused because OpenDive stopped unexpectedly. Resume only if the user asks"
    case .success, nil: why = ""
    }
    return "task \(task.id) [\(task.state.rawValue)\(why)] \(task.title)"
  }
  private static func preview(_ text: String) -> String {
    let line = text.split(whereSeparator: \.isNewline).joined(separator: " / ")
    return line.count > 160 ? line.prefix(160) + "…" : line
  }
  private static func stamp(_ date: Date) -> String {
    date.formatted(.iso8601.year().month().day().dateTimeSeparator(.space).time(includingFractionalSeconds: false))
  }
}
