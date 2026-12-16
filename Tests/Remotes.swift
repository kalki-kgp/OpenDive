import Foundation
import Network

/// Two Macs in one process, over a real encrypted connection on this machine.
@MainActor func testRemote() async throws {
  let code = PairingCode.new()
  expect(try PairingCode.clean(code.lowercased()).count == 20, "a typed code works in any case")
  expectProblem("a short code") { _ = try PairingCode.clean("ABCD-1234") }
  expect(PairingCode.new() != code, "every code is different")

  let hands = FakeHands()
  var free = true
  var visitors: [String?] = []
  var asked: Connection.Coordinates?
  let host = RemoteHost(hands: hands, isFree: { free }) { coordinates, _ in asked = coordinates }
  host.onVisitor = { visitors.append($0) }
  try await host.start(code: code, advertised: false)
  defer { host.stop() }
  let place = NWEndpoint.hostPort(host: "127.0.0.1", port: host.port!)
  let model = Connection(name: "Fake", coordinates: .pixels, style: .lines)

  // A wrong code never gets in
  let stranger = RemoteHands(endpoint: place, code: PairingCode.new()) { model }
  do {
    _ = try await stranger.look(after: nil)
    expect(false, "a wrong code was let in")
  } catch { expect(error is Problem, "a wrong code is refused: \(error)") }
  expect(visitors.isEmpty && hands.looks == 0, "and sees nothing")

  // A whole request, run on the other Mac
  let away = RemoteHands(endpoint: place, code: code) { model }
  var preferences = Preferences()
  preferences.connections = [model]
  let engine = FakeEngine(["click 10,20\nclick \"Save\"\npress cmd+s\nbox 1,1,5,5 red id a", "done Saved."])
  let session = Session(preferences, store: try WorkStore(), hands: away, engine: { _ in engine })
  session.submit("save it over there")
  await session.finish()
  expectEqual(session.problem, nil, "no problem")
  expectEqual(hands.done.count, 4, "every step runs on the other Mac")
  expectEqual(hands.done[1], .click(.left, at: Spot(x: 0, y: 0, name: "Save"), count: 1), "exactly as asked")
  expectEqual(asked, .pixels, "pictures suit this Mac's model")
  expectEqual(visitors.compactMap { $0 }.count, 1, "the other Mac knows who is there")
  expectEqual(engine.requests.first?.turns.last?.pictures, [Data([1])], "the picture arrives")

  // The person at the other Mac comes first
  hands.acted = true
  let look = try await away.look(after: nil)
  do {
    _ = try await away.perform(.click(.left, at: nil, count: 1), in: look)
    expect(false, "clicked on an old picture")
  } catch { expect(error.localizedDescription.contains("out of date"), "their clicks make the picture out of date") }
  hands.acted = false

  // One visitor at a time, and never while that Mac is working
  let second = RemoteHands(endpoint: place, code: code) { model }
  do {
    _ = try await second.look(after: nil)
    expect(false, "two visitors")
  } catch { expect(error.localizedDescription.contains("busy"), "a second visitor waits") }
  free = false
  do {
    _ = try await away.look(after: nil)
    expect(false, "looked while busy")
  } catch { expect(error.localizedDescription.contains("busy"), "not while it's busy") }
  free = true

  // Stop on the other Mac ends the visit
  host.dismiss()
  try await Task.sleep(for: .milliseconds(150))
  expect(visitors.last == .some(nil), "stopping ends the visit")
  let before = hands.done.count
  hands.slow = 2
  let slow = Task { try await away.perform(.press(Chord(modifiers: [], key: "return")), in: look) }
  try await Task.sleep(for: .milliseconds(200))
  await away.letGo()
  slow.cancel()
  try await Task.sleep(for: .milliseconds(100))
  expectEqual(hands.done.count, before, "letting go cancels the step in progress")
  away.disconnect()
}
