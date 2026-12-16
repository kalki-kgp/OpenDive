import AppKit
import CoreImage
import CoreMedia
import ScreenCaptureKit

struct VideoSettings: Codable, Equatable {
  /// Width of the picture the model sees, in pixels.
  var width = 1280
  /// How often the screen is captured.
  var captureRate = 10.0
  /// How often a frame is kept for the model.
  var modelRate = 3.0
  var quality = 0.7
  /// Turn speech the Mac plays into text for the model, and how much of it to give, in seconds.
  var hearsMac = false
  var heardSeconds = 60.0
  /// Let the model see OpenDive's own windows and drawings.
  var showsOpenDive = false
  /// Keep private browser windows out of the pictures.
  var hidesPrivateWindows = true
  var showsPointer = true
  /// Add the names and exact positions of buttons and fields, which makes clicks land.
  var listsControls = true
  /// Add a small picture of every other display.
  var showsOtherDisplays = true
}

struct Frame: Equatable, Codable, Sendable {
  var id: Int
  /// Seconds since the Mac started, when the picture was taken.
  var time: Double
  var jpeg: Data
  var size: CGSize
  var signature: [UInt8]

  /// 0 for the same picture, 1 for black against white.
  static func change(_ a: [UInt8], _ b: [UInt8]) -> Double {
    guard a.count == b.count, !a.isEmpty else { return 1 }
    var moved = 0
    for i in a.indices where abs(Int(a[i]) - Int(b[i])) > 12 { moved += 1 }
    return Double(moved) / Double(a.count)
  }

  /// The frames that best show what happened: the newest, plus earlier ones that differ, oldest
  /// first. A still screen gives one frame, so nothing is spent on repeats.
  static func story(_ frames: [Frame], count: Int, window: Double) -> [Frame] {
    guard let newest = frames.last, count > 0 else { return [] }
    let recent = frames.filter { newest.time - $0.time <= window }
    var chosen = [newest]
    let spacing = window / Double(max(1, count))
    for frame in recent.dropLast().reversed() {
      guard chosen.count < count else { break }
      let next = chosen.last!
      if next.time - frame.time >= spacing * 0.6, change(frame.signature, next.signature) > 0.004 { chosen.append(frame) }
    }
    return chosen.reversed()
  }
}

struct DisplayInfo: Equatable, Identifiable, Sendable {
  var id: CGDirectDisplayID
  /// 1 for the main display, then left to right.
  var number: Int
  var name: String
  var bounds: CGRect

  @MainActor static func all() -> [DisplayInfo] {
    let key = NSDeviceDescriptionKey("NSScreenNumber")
    let main = CGMainDisplayID()
    let screens = NSScreen.screens.compactMap { screen -> (CGDirectDisplayID, String)? in
      (screen.deviceDescription[key] as? CGDirectDisplayID).map { ($0, screen.localizedName) }
    }
    let sorted = screens.sorted { a, b in
      if (a.0 == main) != (b.0 == main) { return a.0 == main }
      return CGDisplayBounds(a.0).minX < CGDisplayBounds(b.0).minX
    }
    return sorted.enumerated().map { DisplayInfo(id: $1.0, number: $0 + 1, name: $1.1, bounds: CGDisplayBounds($1.0)) }
  }
}

/// A live picture of one display. Frames stay in memory only, and only the last few seconds.
final class ScreenFeed: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
  private let queue = DispatchQueue(label: "OpenDive screen", qos: .userInitiated)
  private let soundQueue = DispatchQueue(label: "OpenDive sound", qos: .userInitiated)
  let sound = MacSound()
  private let lock = NSLock()
  private let pictures = CIContext(options: [.cacheIntermediates: false])
  private var stream: SCStream?
  private var recording: SCRecordingOutput?
  private var frames: [Frame] = []
  private var newest: (buffer: CVPixelBuffer, time: Double)?
  /// Last time macOS said the screen is as in the newest frame.
  private var confirmed = 0.0
  private var nextID = 1
  private(set) var display: DisplayInfo?
  private(set) var settings = VideoSettings()
  private(set) var hidden: Set<String> = []
  private var drawings: Set<CGWindowID> = []
  /// The private windows being left out, and the other windows of the same apps.
  private var privacy: [UInt32: Bool] = [:]
  private var lookout: Task<Void, Never>?
  /// Pictures from before this time show something that must not be seen.
  private var notBefore = 0.0
  /// The recording being made, so its log can be saved next to it.
  private var file: (url: URL, began: Date)?
  var onFailure: (@Sendable (String) -> Void)?

  static var allowed: Bool { CGPreflightScreenCaptureAccess() }
  var isRunning: Bool { lock.withLock { stream != nil } }

  /// `drawings` are OpenDive's own windows the model should see: what it drew, never the composer.
  func start(_ display: DisplayInfo, _ settings: VideoSettings, drawings: Set<CGWindowID> = [], hiding hidden: Set<String> = [], recording options: RecordingSettings? = nil) async throws {
    await stop()
    let content: SCShareableContent
    do { content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) } catch {
      throw Problem("Allow OpenDive to see the screen in System Settings, Privacy & Security, Screen & System Audio Recording.")
    }
    guard let source = content.displays.first(where: { $0.displayID == display.id }) else {
      throw Problem("Display \(display.number) is not connected.")
    }
    let filter = Self.filter(source, content, settings, hidden, drawings)
    let config = SCStreamConfiguration()
    let size = Self.size(of: display.bounds.size, width: settings.width)
    config.width = Int(size.width)
    config.height = Int(size.height)
    config.minimumFrameInterval = CMTime(seconds: 1 / max(1, settings.captureRate), preferredTimescale: 600)
    config.pixelFormat = kCVPixelFormatType_32BGRA
    config.showsCursor = settings.showsPointer
    config.queueDepth = 5
    config.captureMicrophone = options?.includesMicrophone == true
    config.capturesAudio = options?.includesSound == true || settings.hearsMac
    config.excludesCurrentProcessAudio = settings.hearsMac
    let stream = SCStream(filter: filter, configuration: config, delegate: self)
    try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
    if settings.hearsMac { try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: soundQueue) }
    if let options { recording = try record(stream, options) }
    try await stream.startCapture()
    lock.withLock {
      self.stream = stream
      self.display = display
      self.settings = settings
      self.hidden = hidden
      self.drawings = drawings
      privacy = [:]
      notBefore = 0
    }
    guard settings.hidesPrivateWindows else { return }
    _ = await hidePrivateWindows()
    // One may open in the middle of a job, and a recording runs the whole time.
    lookout = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .milliseconds(400))
        _ = await self?.hidePrivateWindows()
      }
    }
  }
  private static func filter(
    _ display: SCDisplay, _ content: SCShareableContent, _ settings: VideoSettings, _ hidden: Set<String>, _ drawings: Set<CGWindowID>
  ) -> SCContentFilter {
    let secret = settings.hidesPrivateWindows
      ? Set(content.windows.filter { WindowInfo.isPrivate($0.title ?? "") }.compactMap { $0.owningApplication?.processID }) : []
    let out = content.applications.filter {
      $0.processID == ProcessInfo.processInfo.processIdentifier ? !settings.showsOpenDive : hidden.contains($0.bundleIdentifier) || secret.contains($0.processID)
    }
    // A browser with a private window is left out, except for its other windows.
    let kept = content.windows.filter { window in
      if drawings.contains(window.windowID) { return true }
      guard let app = window.owningApplication, secret.contains(app.processID), !hidden.contains(app.bundleIdentifier) else { return false }
      return !WindowInfo.isPrivate(window.title ?? "")
    }
    return SCContentFilter(display: display, excludingApplications: out, exceptingWindows: kept)
  }
  /// Updates the pictures when a private window opened or closed. True when earlier ones were dropped.
  func hidePrivateWindows() async -> Bool {
    let now = WindowInfo.privacy(WindowInfo.visible())
    let changed = lock.withLock {
      guard stream != nil, settings.hidesPrivateWindows, now != privacy else { return false }
      privacy = now
      return true
    }
    if changed { await refilter(dropping: true) }
    return changed
  }
  private func refilter(dropping: Bool) async {
    let (stream, display, settings, hidden, drawings) = lock.withLock { (self.stream, self.display, self.settings, self.hidden, self.drawings) }
    guard let stream, let display, let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
      let source = content.displays.first(where: { $0.displayID == display.id })
    else { return }
    do { try await stream.updateContentFilter(Self.filter(source, content, settings, hidden, drawings)) } catch {
      Log.shared.add(.problem, "Updating what the model sees: \(error.localizedDescription)")
    }
    guard dropping else { return }
    lock.withLock {
      notBefore = ProcessInfo.processInfo.systemUptime
      (frames, newest) = ([], nil)
    }
  }

  /// Shows the model a window that opened after the feed started.
  func include(_ drawings: Set<CGWindowID>) async {
    let changed = lock.withLock {
      defer { self.drawings = drawings }
      return stream != nil && self.drawings != drawings
    }
    if changed, !settings.showsOpenDive { await refilter(dropping: false) }
  }

  private func record(_ stream: SCStream, _ options: RecordingSettings) throws -> SCRecordingOutput {
    let folder = URL(filePath: NSString(string: options.folder).expandingTildeInPath, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let name = DateFormatter()
    name.locale = Locale(identifier: "en_US_POSIX")
    name.dateFormat = "yyyy-MM-dd HH.mm.ss"
    let config = SCRecordingOutputConfiguration()
    config.outputURL = folder.appending(path: "OpenDive \(name.string(from: .now)).mp4")
    config.outputFileType = .mp4
    let output = SCRecordingOutput(configuration: config, delegate: RecordingLog.shared)
    try stream.addRecordingOutput(output)
    file = (config.outputURL, .now)
    Log.shared.add(.info, "Recording to \(config.outputURL.path(percentEncoded: false))")
    return output
  }
  /// Ends the recording file and carries on in a new one.
  func splitRecording(_ options: RecordingSettings) throws {
    guard let stream = lock.withLock({ self.stream }), let old = recording else { return }
    try stream.removeRecordingOutput(old)
    finishFile()
    recording = try record(stream, options)
  }

  private func finishFile() {
    guard let file else { return }
    self.file = nil
    let lines = Log.shared.all().filter { $0.time >= file.began }.map(\.line).joined(separator: "\n")
    try? Data(lines.utf8).write(to: file.url.deletingPathExtension().appendingPathExtension("log"))
  }

  func stop() async {
    let old = lock.withLock {
      defer {
        stream = nil
        recording = nil
        frames = []
        newest = nil
        confirmed = 0
      }
      return stream
    }
    lookout?.cancel()
    lookout = nil
    try? await old?.stopCapture()
    sound.stop()
    finishFile()
  }

  static func size(of display: CGSize, width: Int) -> CGSize {
    // Even numbers: the video encoder needs them.
    let wide = Double(max(320, min(3840, min(width, Int(display.width * 2)))) / 2 * 2)
    return CGSize(width: wide, height: (wide * display.height / display.width / 2).rounded() * 2)
  }

  // MARK: Frames

  func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
    if type == .audio {
      if sample.isValid { sound.take(sample) }
      return
    }
    guard type == .screen, sample.isValid,
      let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
      let raw = info[.status] as? Int, let status = SCFrameStatus(rawValue: raw)
    else { return }
    let time = sample.presentationTimeStamp.seconds
    if status == .idle {
      lock.withLock { confirmed = max(confirmed, time) }
      return
    }
    guard status == .complete, let buffer = sample.imageBuffer else { return }
    let due = lock.withLock {
      guard time >= notBefore else { return false }
      newest = (buffer, time)
      confirmed = max(confirmed, time)
      return time - (frames.last?.time ?? 0) >= 1 / max(0.2, settings.modelRate) - 0.01
    }
    if due { keep(buffer, time) }
  }
  func stream(_ stream: SCStream, didStopWithError error: Error) {
    lock.withLock { self.stream = nil }
    onFailure?("The screen feed stopped: \(error.localizedDescription)")
  }

  @discardableResult
  private func keep(_ buffer: CVPixelBuffer, _ time: Double) -> Frame? {
    let image = CIImage(cvPixelBuffer: buffer)
    let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
      let jpeg = pictures.jpegRepresentation(of: image, colorSpace: space, options: [quality: settings.quality])
    else { return nil }
    let size = CGSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
    let signature = Self.signature(buffer)
    return lock.withLock {
      if let last = frames.last, last.time >= time { return last }
      let frame = Frame(id: nextID, time: time, jpeg: jpeg, size: size, signature: signature)
      nextID += 1
      frames.append(frame)
      if frames.count > 40 { frames.removeFirst(frames.count - 40) }
      return frame
    }
  }
  /// Brightness at 96 by 60 points, enough to notice a menu opening or text being typed.
  private static func signature(_ buffer: CVPixelBuffer) -> [UInt8] {
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else { return [] }
    let (w, h, row) = (CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer), CVPixelBufferGetBytesPerRow(buffer))
    var out = [UInt8](repeating: 0, count: 96 * 60)
    for y in 0..<60 {
      for x in 0..<96 {
        // A few samples per cell, so thin text isn't missed.
        var sum = 0
        for k in 0..<4 {
          let px = (x * 4 + k) * w / 384
          let p = base + (y * h / 60 + k * h / 240) * row + px * 4
          sum += Int(p[0]) + Int(p[1]) * 2 + Int(p[2])
        }
        out[y * 96 + x] = UInt8(sum / 16)
      }
    }
    return out
  }

  /// The newest picture, as it is now.
  func latest() -> Frame? {
    let (newest, last) = lock.withLock { (self.newest, frames.last) }
    guard let newest else { return last }
    if let last, last.time >= newest.time { return last }
    return keep(newest.buffer, newest.time) ?? last
  }
  /// Waits for a picture taken after the time given, then for the screen to stop changing.
  func settled(after time: Double, quiet: Double = 0.18, timeout: Double = 1.6) async throws -> Frame? {
    let end = ProcessInfo.processInfo.systemUptime + timeout
    var last: [UInt8] = []
    var still = 0.0
    while ProcessInfo.processInfo.systemUptime < end {
      try await Task.sleep(for: .milliseconds(40))
      let now = ProcessInfo.processInfo.systemUptime
      guard lock.withLock({ confirmed }) > time, let frame = latest() else { continue }
      if Frame.change(frame.signature, last) > 0.002 {
        last = frame.signature
        still = now
      } else if now - still >= quiet {
        break
      }
    }
    return latest()
  }
  func story(count: Int, window: Double) -> [Frame] {
    _ = latest()
    return Frame.story(lock.withLock { frames }, count: count, window: window)
  }

  /// One small picture of another display.
  static func thumbnail(of display: DisplayInfo, _ settings: VideoSettings, hiding hidden: Set<String> = [], width: Int = 480) async -> Data? {
    guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
      let source = content.displays.first(where: { $0.displayID == display.id })
    else { return nil }
    let config = SCStreamConfiguration()
    let size = size(of: display.bounds.size, width: width)
    (config.width, config.height) = (Int(size.width), Int(size.height))
    let filter = filter(source, content, settings, hidden, [])
    guard let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) else { return nil }
    return NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.6])
  }
}

final class RecordingLog: NSObject, SCRecordingOutputDelegate, @unchecked Sendable {
  static let shared = RecordingLog()
  func recordingOutput(_ output: SCRecordingOutput, didFailWithError error: Error) {
    Log.shared.add(.problem, "Recording stopped: \(error.localizedDescription)")
  }
}
