import Foundation

// A small test runner, so the tests need nothing beyond the compiler.
var checks = 0
var failures = 0

func expect(_ passed: Bool, _ what: String, line: Int = #line) {
  checks += 1
  if !passed {
    failures += 1
    print("  ✗ line \(line): \(what)")
  }
}
func expectEqual<T: Equatable>(_ got: T, _ want: T, _ what: String, line: Int = #line) {
  expect(got == want, "\(what)\n      got  \(got)\n      want \(want)", line: line)
}
func expectProblem(_ what: String, line: Int = #line, _ body: () throws -> Void) {
  do {
    try body()
    expect(false, "\(what): expected a problem", line: line)
  } catch { expect(error is Problem, "\(what): \(error)", line: line) }
}

let suites: [(String, () async throws -> Void)] = [
  ("commands", testCommands),
  ("work", testWork),
  ("engines", testEngines),
  ("input", testInput),
  ("screen", testScreen),
  ("sessions", testSessions),
  ("tools", testTools),
  ("remote", testRemote),
]

setvbuf(stdout, nil, _IOLBF, 0)  // so a crash doesn't lose what was printed
let wanted = Set(CommandLine.arguments.dropFirst())
let began = Date()
for (index, suite) in suites.enumerated() where wanted.isEmpty || wanted.contains(suite.0) {
  let before = failures
  do { try await suite.1() } catch { expect(false, "\(suite.0) stopped: \(error.localizedDescription)") }
  print("\(index + 1)/\(suites.count) \(suite.0) \(failures == before ? "ok" : "FAILED") \(String(format: "%.1fs", Date().timeIntervalSince(began)))")
}
print("\(checks - failures)/\(checks) checks passed")
exit(failures == 0 ? 0 : 1)
