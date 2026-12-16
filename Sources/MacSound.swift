import AVFoundation
import ScreenCaptureKit
import Speech

/// Turns what the Mac is playing into text, so a model that can't hear can still follow a video or
/// a call. It runs on this Mac and keeps only the last minute or so.
final class MacSound: @unchecked Sendable {
  private let lock = NSLock()
  private var lines: [(time: Double, text: String)] = []
  private var current = ""
  private var input: AsyncStream<AnalyzerInput>.Continuation?
  private var analyzer: SpeechAnalyzer?
  private var reading: Task<Void, Never>?
  private var converter: AVAudioConverter?
  private var wanted: AVAudioFormat?

  func start(language: String) async throws {
    stop()
    let transcriber = SpeechTranscriber(
      locale: try await Speech.locale(language), transcriptionOptions: [], reportingOptions: [.volatileResults], attributeOptions: [])
    if let download = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) { try await download.downloadAndInstall() }
    guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
      throw Problem("The Mac's sound can't be turned into text.")
    }
    let (stream, input) = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .bufferingNewest(300))
    let analyzer = SpeechAnalyzer(modules: [transcriber])
    try await analyzer.start(inputSequence: stream)
    lock.withLock { (self.input, self.analyzer, wanted, converter) = (input, analyzer, format, nil) }
    reading = Task { [weak self] in
      do {
        for try await result in transcriber.results {
          let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
          self?.heard(text, final: result.isFinal, at: ProcessInfo.processInfo.systemUptime)
        }
      } catch { Log.shared.add(.problem, "Hearing the Mac: \(error.localizedDescription)") }
    }
  }
  func stop() {
    let old = lock.withLock {
      defer { (input, analyzer, converter, wanted, lines, current) = (nil, nil, nil, nil, [], "") }
      input?.finish()
      return analyzer
    }
    reading?.cancel()
    reading = nil
    if let old { Task { await old.cancelAndFinishNow() } }
  }

  func heard(_ text: String, final: Bool, at time: Double) {
    lock.withLock {
      if final {
        if !text.isEmpty { lines.append((time, text)) }
        current = ""
        lines.removeAll { time - $0.time > 300 }
      } else {
        current = text
      }
    }
  }
  /// What was said during the last seconds.
  func recent(_ seconds: Double, now: Double = ProcessInfo.processInfo.systemUptime) -> String {
    lock.withLock { (lines.filter { now - $0.time <= seconds }.map(\.text) + [current]).filter { !$0.isEmpty }.joined(separator: " ") }
  }

  /// Takes sound from the screen feed, on its own queue.
  func take(_ sample: CMSampleBuffer) {
    guard let (input, wanted) = lock.withLock({ self.input.flatMap { i in self.wanted.map { (i, $0) } } }) else { return }
    try? sample.withAudioBufferList { list, _ in
      guard var description = sample.formatDescription?.audioStreamBasicDescription,
        let format = AVAudioFormat(streamDescription: &description),
        let buffer = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: list.unsafePointer)
      else { return }
      if converter?.inputFormat != format { converter = AVAudioConverter(from: format, to: wanted) }
      let room = AVAudioFrameCount(Double(buffer.frameLength) * wanted.sampleRate / format.sampleRate) + 64
      guard let converter, let result = AVAudioPCMBuffer(pcmFormat: wanted, frameCapacity: room) else { return }
      var given = false
      var error: NSError?
      converter.convert(to: result, error: &error) { _, status in
        status.pointee = given ? .noDataNow : .haveData
        defer { given = true }
        return given ? nil : buffer
      }
      if error == nil, result.frameLength > 0 { input.yield(AnalyzerInput(buffer: result)) }
    }
  }
}
