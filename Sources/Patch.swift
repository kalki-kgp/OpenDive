import Foundation

/// Edits to memory files, in the patch format coding models already know:
///
///     *** Begin Patch
///     *** Update File: notes.md
///     @@ optional line to start from
///      unchanged line
///     -old line
///     +new line
///     *** End Patch
struct Patch: Equatable {
  enum Line: Equatable {
    case keep(String)
    case add(String)
    case remove(String)
  }
  struct Chunk: Equatable {
    var anchor: String?
    var lines: [Line] = []
    var endOfFile = false
  }
  enum Edit: Equatable {
    case add(String, String)
    case update(String, [Chunk])
    case delete(String)
  }
  var edits: [Edit] = []

  init(_ text: String) throws {
    var lines = text.components(separatedBy: "\n")
    while lines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { lines.removeLast() }
    while lines.first?.trimmingCharacters(in: .whitespaces).isEmpty == true { lines.removeFirst() }
    guard lines.first == "*** Begin Patch", lines.last == "*** End Patch", lines.count > 2 else {
      throw Problem("Put the patch between *** Begin Patch and *** End Patch.")
    }
    lines = Array(lines[1..<(lines.count - 1)])
    var i = 0
    func path(_ line: String, _ prefix: String) -> String? {
      guard line.hasPrefix(prefix) else { return nil }
      return String(line.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
    }
    while i < lines.count {
      let head = lines[i]
      i += 1
      if let file = path(head, "*** Delete File:") {
        edits.append(.delete(file))
      } else if let file = path(head, "*** Add File:") {
        var body: [String] = []
        while i < lines.count, !lines[i].hasPrefix("*** ") {
          guard lines[i].hasPrefix("+") else { throw Problem("Each line of a new file starts with +.") }
          body.append(String(lines[i].dropFirst()))
          i += 1
        }
        edits.append(.add(file, body.joined(separator: "\n") + (body.isEmpty ? "" : "\n")))
      } else if let file = path(head, "*** Update File:") {
        var chunks: [Chunk] = []
        while i < lines.count, !lines[i].hasPrefix("*** ") || lines[i] == "*** End of File" {
          let line = lines[i]
          i += 1
          if line.hasPrefix("@@") {
            let anchor = line.dropFirst(2).trimmingCharacters(in: .whitespaces)
            chunks.append(Chunk(anchor: anchor.isEmpty ? nil : anchor))
            continue
          }
          if chunks.isEmpty { chunks.append(Chunk()) }
          if line == "*** End of File" {
            chunks[chunks.count - 1].endOfFile = true
          } else if line.hasPrefix("+") {
            chunks[chunks.count - 1].lines.append(.add(String(line.dropFirst())))
          } else if line.hasPrefix("-") {
            chunks[chunks.count - 1].lines.append(.remove(String(line.dropFirst())))
          } else if line.hasPrefix(" ") || line.isEmpty {
            chunks[chunks.count - 1].lines.append(.keep(String(line.dropFirst())))
          } else {
            throw Problem("Each changed line starts with +, - or a space. Got “\(line.prefix(40))”.")
          }
        }
        guard !chunks.isEmpty, chunks.allSatisfy({ !$0.lines.isEmpty }) else {
          throw Problem("The update for \(file) changes nothing.")
        }
        edits.append(.update(file, chunks))
      } else {
        throw Problem("Expected Add File, Update File or Delete File. Got “\(head.prefix(40))”.")
      }
    }
    guard !edits.isEmpty else { throw Problem("The patch changes no files.") }
  }

  static func apply(_ chunks: [Chunk], to text: String, name: String) throws -> String {
    var lines = text.components(separatedBy: "\n")
    let endsWithBreak = lines.last == ""
    if endsWithBreak { lines.removeLast() }
    var from = 0
    for chunk in chunks {
      if let anchor = chunk.anchor {
        guard
          let at = lines[from...].firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == anchor })
        else { throw Problem("Could not find “\(anchor.prefix(60))” in \(name).") }
        from = at + 1
      }
      let old = chunk.lines.compactMap { line -> String? in
        switch line {
        case .keep(let s), .remove(let s): s
        case .add: nil
        }
      }
      let new = chunk.lines.compactMap { line -> String? in
        switch line {
        case .keep(let s), .add(let s): s
        case .remove: nil
        }
      }
      let start: Int
      if old.isEmpty {
        start = chunk.anchor == nil ? lines.count : from
      } else {
        func matches(_ i: Int) -> Bool {
          i >= 0 && i + old.count <= lines.count && Array(lines[i..<(i + old.count)]) == old
            && (!chunk.endOfFile || i + old.count == lines.count)
        }
        guard let found = (from..<max(from, lines.count)).first(where: matches) else {
          throw Problem("Could not find the lines to change in \(name). Read it again first.")
        }
        start = found
      }
      lines.replaceSubrange(start..<(start + old.count), with: new)
      from = start + new.count
    }
    return lines.joined(separator: "\n") + (endsWithBreak || text.isEmpty ? "\n" : "")
  }
}
