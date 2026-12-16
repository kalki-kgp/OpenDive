import AppKit
import CoreGraphics
import Foundation

/// How long OpenDive stays out of the way after the user does something, in milliseconds.
struct QuietPeriods: Codable, Equatable {
  var pointer = 600.0
  var keyboard = 900.0
  var click = 700.0
}

/// When the user last touched the mouse or keyboard, and whether a step may go ahead.
struct UserActivity: Equatable {
  enum Kind { case pointer, keyboard, click }
  var last: [Kind: Double] = [:]
  var buttonsDown = 0

  mutating func note(_ kind: Kind, at time: Double) { last[kind] = time }

  /// Seconds until an action of this kind may run. Zero means now.
  ///
  /// A moving mouse holds back pointer steps, typing holds back keys and clicks (a click would move
  /// the text cursor away), and a click holds back everything.
  func wait(for scope: Action.Scope, at now: Double, _ quiet: QuietPeriods) -> Double {
    guard scope != .passive, scope != .drawing else { return 0 }
    if buttonsDown > 0 { return 0.1 }
    func left(_ kind: Kind, _ milliseconds: Double) -> Double {
      last[kind].map { max(0, $0 + milliseconds / 1000 - now) } ?? 0
    }
    var wait = left(.click, quiet.click)
    if scope == .pointer || scope == .button { wait = max(wait, left(.pointer, quiet.pointer)) }
    if scope == .keyboard || scope == .button { wait = max(wait, left(.keyboard, quiet.keyboard)) }
    return wait
  }
}

/// Watches the real mouse and keyboard. It records only when something happened, never which key,
/// apart from Escape (pressed twice to stop) and Tab (to skip the pause before a click).
final class InputWatch: @unchecked Sendable {
  private let lock = NSLock()
  private var activity = UserActivity()
  private var lastEscape = 0.0
  private var taken = 0.0
  private var port: CFMachPort?
  private var thread: Thread?
  private var loop: CFRunLoop?
  /// Both are called on the watching thread.
  var onStop: (@Sendable () -> Void)?
  /// Returns true when Tab was used, so the app in front doesn't get it.
  var onTab: (@Sendable () -> Bool)?
  var quiet = QuietPeriods()

  var isRunning: Bool { lock.withLock { port != nil } }

  @discardableResult
  func start() -> Bool {
    guard !isRunning else { return true }
    let types: [CGEventType] = [
      .mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown, .rightMouseUp,
      .rightMouseDragged, .otherMouseDown, .otherMouseUp, .otherMouseDragged, .scrollWheel, .keyDown, .flagsChanged,
    ]
    let mask = types.reduce(CGEventMask(0)) { $0 | 1 << CGEventMask($1.rawValue) }
    let me = Unmanaged.passUnretained(self).toOpaque()
    guard
      let port = CGEvent.tapCreate(
        tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask,
        callback: { _, type, event, me in
          guard let me else { return Unmanaged.passUnretained(event) }
          let watch = Unmanaged<InputWatch>.fromOpaque(me).takeUnretainedValue()
          return watch.saw(type, event) ? nil : Unmanaged.passUnretained(event)
        }, userInfo: me)
    else { return false }
    lock.withLock { self.port = port }
    let thread = Thread { [weak self] in
      let source = CFMachPortCreateRunLoopSource(nil, port, 0)
      CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
      self?.lock.withLock { self?.loop = CFRunLoopGetCurrent() }
      CGEvent.tapEnable(tap: port, enable: true)
      CFRunLoopRun()
    }
    thread.name = "OpenDive input watch"
    thread.qualityOfService = .userInteractive
    thread.start()
    self.thread = thread
    return true
  }
  func stop() {
    lock.withLock {
      if let port { CFMachPortInvalidate(port) }
      if let loop { CFRunLoopStop(loop) }
      port = nil
      loop = nil
      activity = UserActivity()
    }
    thread = nil
  }

  func wait(for scope: Action.Scope) -> Double {
    lock.withLock { activity.wait(for: scope, at: ProcessInfo.processInfo.systemUptime, quiet) }
  }

  /// The last time the user moved the mouse, clicked or scrolled.
  func lastMoved() -> Double { lock.withLock { max(activity.last[.pointer] ?? 0, activity.last[.click] ?? 0) } }
  /// The last time the user clicked or typed, which can change the screen. Moving the mouse or
  /// holding a modifier (as dictation apps ask for) does not count.
  func lastTaken() -> Double { lock.withLock { taken } }

  /// Returns true to keep the event from the app in front.
  private func saw(_ type: CGEventType, _ event: CGEvent) -> Bool {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
      if let port = lock.withLock({ port }) { CGEvent.tapEnable(tap: port, enable: true) }
      return false
    }
    guard event.getIntegerValueField(.eventSourceUserData) != OwnInput.mark else { return false }
    let now = ProcessInfo.processInfo.systemUptime
    switch type {
    case .mouseMoved, .scrollWheel: lock.withLock { activity.note(.pointer, at: now) }
    case .leftMouseDown, .rightMouseDown, .otherMouseDown:
      lock.withLock {
        activity.note(.click, at: now)
        activity.buttonsDown += 1
        taken = now
      }
    case .leftMouseUp, .rightMouseUp, .otherMouseUp:
      lock.withLock {
        activity.note(.click, at: now)
        activity.buttonsDown = max(0, activity.buttonsDown - 1)
      }
    case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged: lock.withLock { activity.note(.click, at: now) }
    case .flagsChanged: lock.withLock { activity.note(.keyboard, at: now) }
    case .keyDown:
      let code = event.getIntegerValueField(.keyboardEventKeycode)
      let plain = event.flags.isDisjoint(with: [.maskCommand, .maskControl, .maskAlternate, .maskShift])
      if code == 48, plain, onTab?() == true { return true }
      if code == 53, plain, event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
        let twice = lock.withLock {
          defer { lastEscape = now }
          return now - lastEscape < 0.5
        }
        if twice { onStop?() }
      }
      lock.withLock {
        activity.note(.keyboard, at: now)
        taken = now
      }
    default: break
    }
    return false
  }
}
