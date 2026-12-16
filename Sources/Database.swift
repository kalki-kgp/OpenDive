import Foundation
import SQLite3

/// A thin wrapper over SQLite. Used from one queue at a time (see `WorkStore`).
final class Database {
  enum Value: Equatable {
    case null
    case int(Int)
    case real(Double)
    case text(String)
    var int: Int? { if case .int(let v) = self { v } else { nil } }
    var real: Double? {
      switch self {
      case .real(let v): v
      case .int(let v): Double(v)
      default: nil
      }
    }
    var text: String? { if case .text(let v) = self { v } else { nil } }
  }
  private var handle: OpaquePointer?
  private static let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

  init(path: String) throws {
    guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK else {
      let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
      sqlite3_close(handle)
      throw Problem("Could not open the saved tasks: \(message)")
    }
    // It holds everything asked and done, so it's only for this user. SQLite gives its side files the same access.
    if path != ":memory:" { chmod(path, 0o600) }
    sqlite3_busy_timeout(handle, 2000)
    try run("PRAGMA journal_mode=WAL")
    try run("PRAGMA foreign_keys=ON")
  }
  deinit { sqlite3_close_v2(handle) }

  var lastID: Int { Int(sqlite3_last_insert_rowid(handle)) }
  var changes: Int { Int(sqlite3_changes(handle)) }

  @discardableResult
  func run(_ sql: String, _ values: [Value] = []) throws -> [[Value]] {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else { throw failure() }
    defer { sqlite3_finalize(statement) }
    for (i, value) in values.enumerated() {
      let n = Int32(i + 1)
      let code: Int32
      switch value {
      case .null: code = sqlite3_bind_null(statement, n)
      case .int(let v): code = sqlite3_bind_int64(statement, n, Int64(v))
      case .real(let v): code = sqlite3_bind_double(statement, n, v)
      case .text(let v): code = sqlite3_bind_text(statement, n, v, -1, Self.copy)
      }
      guard code == SQLITE_OK else { throw failure() }
    }
    var rows: [[Value]] = []
    while true {
      switch sqlite3_step(statement) {
      case SQLITE_DONE: return rows
      case SQLITE_ROW:
        rows.append(
          (0..<sqlite3_column_count(statement)).map { column in
            switch sqlite3_column_type(statement, column) {
            case SQLITE_INTEGER: .int(Int(sqlite3_column_int64(statement, column)))
            case SQLITE_FLOAT: .real(sqlite3_column_double(statement, column))
            case SQLITE_TEXT: .text(String(cString: sqlite3_column_text(statement, column)))
            default: .null
            }
          })
      default: throw failure()
      }
    }
  }

  /// All of it happens, or none of it does.
  func transaction<T>(_ body: () throws -> T) throws -> T {
    try run("BEGIN IMMEDIATE")
    do {
      let value = try body()
      try run("COMMIT")
      return value
    } catch {
      _ = try? run("ROLLBACK")
      throw error
    }
  }
  private func failure() -> Problem {
    Problem("The saved tasks could not be read or changed: \(String(cString: sqlite3_errmsg(handle)))")
  }
}
