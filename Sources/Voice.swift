import AVFoundation
import AppKit
import Speech

/// Puts phrases together into one request and decides when the speaker has finished.
struct SpeechRequest: Equatable {
  private(set) var settled = ""
  private(set) var draft = ""
  private(set) var heardAt = 0.0

  var text: String { (settled + " " + draft).split(whereSeparator: \.isWhitespace).joined(separator: " ") }

  mutating func hear(_ words: String, final: Bool, at time: Double) {
    guard !words.isEmpty || final else { return }
    if final {
      settled = (settled + " " + words).trimmingCharacters(in: .whitespaces)
      draft = ""
    } else {
      draft = words
    }
    heardAt = time
  }
  /// The whole request once there has been enough silence, and then starts over.
  mutating func finished(at time: Double, pause: Double) -> String? {
    // Words that are still changing may mean the speaker is mid-sentence, so wait a little longer.
    guard !text.isEmpty, time - heardAt >= (draft.isEmpty ? pause : pause * 1.8) else { return nil }
    defer { self = SpeechRequest() }
    // A cough or a breath can come out as a lone full stop. That must not interrupt anything.
    return text.contains { $0.isLetter || $0.isNumber } ? text : nil
  }

  /// Words spoken to control OpenDive itself.
  enum Control { case stop, pause, resume }
  static func control(_ text: String) -> Control? {
    let words = text.lowercased().split { !$0.isLetter }.map(String.init)
    switch words.filter({ !["please", "hey", "ok", "okay", "opendive", "open", "dive"].contains($0) }).joined(separator: " ") {
    case "stop", "stop it", "stop now", "stop that", "cancel", "cancel that": return .stop
    case "pause", "wait", "hold on", "wait a moment": return .pause
    case "resume", "continue", "go on", "carry on", "keep going": return .resume
    default: return nil
    }
  }
  /// Whether the microphone probably picked up OpenDive's own voice.
  static func isEcho(_ heard: String, of spoken: String) -> Bool {
    func words(_ s: String) -> [String] { s.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init) }
    let (a, b) = (words(heard), Set(words(spoken)))
    guard a.count >= 2, !b.isEmpty else { return false }
    return Double(a.filter(b.contains).count) / Double(a.count) >= 0.75
  }
}

/// Listens all the time while voice is on, turns speech into text on this Mac, and speaks replies.
@MainActor final class Voice: NSObject, AVSpeechSynthesizerDelegate {
  enum State: Equatable {
    case off, starting, listening, muted
    case failed(String)
  }
  private(set) var state = State.off { didSet { if state != oldValue { onState?(state) } } }
  var onState: ((State) -> Void)?
  /// Words so far, then the full request once the speaker pauses.
  var onDraft: ((String) -> Void)?
  var onRequest: ((String) -> Void)?
  let meter = LoudnessMeter()
  var settings = VoiceSettings()

  private var engine = AVAudioEngine()
  private var analyzer: SpeechAnalyzer?
  private var input: AsyncStream<AnalyzerInput>.Continuation?
  private var reading: Task<Void, Never>?
  private var ending: Task<Void, Never>?
  private var settling: Task<Void, Never>?
  private var request = SpeechRequest()
  private var generation = 0
  private let speaker = AVSpeechSynthesizer()
  private var spoken = ""
  private var spokeUntil = 0.0
  private var changes: NSObjectProtocol?

  override init() {
    super.init()
    speaker.delegate = self
  }
  var isOn: Bool { state != .off }
  var isSpeaking: Bool { speaker.isSpeaking }

  // MARK: Listening

  func start() async {
    guard state == .off || { if case .failed = state { true } else { false } }() else { return }
    generation += 1
    let mine = generation
    state = .starting
    do {
      try await listen(mine)
      guard mine == generation else { return }
      state = .listening
    } catch is CancellationError {} catch {
      guard mine == generation else { return }
      stopInput()
      state = .failed(error.localizedDescription)
      Log.shared.add(.problem, "Voice: \(error.localizedDescription)")
    }
  }
  func stop() {
    generation += 1
    stopInput()
    hush()
    request = SpeechRequest()
    state = .off
  }
  func setMuted(_ muted: Bool) {
    guard state == .listening || state == .muted else { return }
    state = muted ? .muted : .listening
    request = SpeechRequest()
    meter.reset()
    if muted { onDraft?("") }
  }
  private func stopInput() {
    if let changes { NotificationCenter.default.removeObserver(changes) }
    changes = nil
    if engine.isRunning { engine.stop() }
    engine.inputNode.removeTap(onBus: 0)
    input?.finish()
    input = nil
    reading?.cancel()
    ending?.cancel()
    if let analyzer { Task { await analyzer.cancelAndFinishNow() } }
    analyzer = nil
    meter.reset()
  }

  private func listen(_ mine: Int) async throws {
    guard await AVCaptureDevice.requestAccess(for: .audio) else {
      throw Problem("Allow the microphone for OpenDive in System Settings, Privacy & Security, Microphone.")
    }
    let transcriber = SpeechTranscriber(
      locale: try await Speech.locale(settings.language), transcriptionOptions: [], reportingOptions: [.volatileResults, .fastResults],
      attributeOptions: [])
    if let download = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
      Log.shared.add(.voice, "Downloading the speech model")
      try await download.downloadAndInstall()
    }
    guard mine == generation else { throw CancellationError() }
    engine = AVAudioEngine()
    let node = engine.inputNode
    if settings.cancelsEcho {
      // Turns on echo cancellation. Keep other apps' sound at nearly full volume while it's on.
      try? node.setVoiceProcessingEnabled(true)
      node.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false, duckingLevel: .min)
    }
    #if DEVELOPMENT
      let recorded = try testSound.map { try AVAudioFile(forReading: $0) }
      let format = recorded?.processingFormat ?? node.outputFormat(forBus: 0)
    #else
      let format = node.outputFormat(forBus: 0)
    #endif
    guard format.sampleRate > 0, format.channelCount > 0 else { throw Problem("No microphone is connected.") }
    // Voice processing can add channels. Only the first holds the cleaned-up voice.
    guard let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: format.sampleRate, channels: 1, interleaved: false),
      let wanted = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber], considering: mono),
      let converter = AVAudioConverter(from: mono, to: wanted)
    else { throw Problem("This microphone's sound format isn't supported.") }
    let (stream, input) = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .bufferingNewest(200))
    self.input = input
    let analyzer = SpeechAnalyzer(modules: [transcriber])
    self.analyzer = analyzer
    // Names it would otherwise mishear.
    let context = AnalysisContext()
    context.contextualStrings[.general] = ["OpenDive", "app", "window"] + NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.compactMap(\.localizedName)
    try? await analyzer.setContext(context)
    try await analyzer.start(inputSequence: stream)
    guard mine == generation else { throw CancellationError() }
    let feed = MicrophoneFeed(converter: converter, mono: mono, wanted: wanted, meter: meter, out: input)
    #if DEVELOPMENT
      if let recorded { Self.play(recorded, into: feed) } else {
        node.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in feed.take(buffer) }
        engine.prepare()
        try engine.start()
      }
    #else
      node.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in feed.take(buffer) }
      engine.prepare()
      try engine.start()
    #endif
    Log.shared.add(.voice, "Listening")

    reading = Task { [weak self] in
      do {
        for try await result in transcriber.results {
          guard let self, self.generation == mine else { return }
          self.heard(String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines), result.isFinal)
        }
      } catch {
        guard let self, self.generation == mine else { return }
        self.state = .failed(error.localizedDescription)
      }
    }
    ending = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .milliseconds(80))
        guard let self, self.generation == mine else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if self.state == .listening, let text = self.request.finished(at: now, pause: self.settings.pause) {
          Log.shared.add(.voice, text)
          self.onRequest?(text)
        }
      }
    }
    // Plugging in headphones changes the input format, so start again with the new one.
    changes = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.inputChanged(mine, format) }
    }
  }

  /// The engine also reports a change when nothing that matters has changed, sometimes several times in a row.
  private func inputChanged(_ mine: Int, _ format: AVAudioFormat) {
    settling?.cancel()
    settling = Task {
      try? await Task.sleep(for: .milliseconds(300))
      guard !Task.isCancelled, generation == mine, isOn else { return }
      #if DEVELOPMENT
        if testSound != nil { return }
      #endif
      if engine.isRunning, engine.inputNode.outputFormat(forBus: 0) == format { return }
      let muted = state == .muted
      generation += 1
      stopInput()
      state = .off
      await start()
      if muted { setMuted(true) }
    }
  }

  #if DEVELOPMENT
    /// A sound file to hear in place of the microphone, at the speed it was spoken, then silence.
    var testSound: URL?
    private static func play(_ file: AVAudioFile, into feed: MicrophoneFeed) {
      let size: AVAudioFrameCount = 1024
      Task.detached {
        let began = ContinuousClock.now
        for n in 0..<Int(40 * file.processingFormat.sampleRate) / Int(size) {
          guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: size) else { return }
          if file.framePosition < file.length { try? file.read(into: buffer, frameCount: size) }
          if buffer.frameLength == 0 {
            buffer.frameLength = size
            for channel in 0..<Int(buffer.format.channelCount) { buffer.floatChannelData?[channel].update(repeating: 0, count: Int(size)) }
          }
          feed.take(buffer)
          try? await Task.sleep(until: began + .seconds(Double((n + 1) * Int(size)) / file.processingFormat.sampleRate), clock: .continuous)
        }
      }
    }
  #endif

  private func heard(_ text: String, _ final: Bool) {
    guard state == .listening else { return }
    let now = ProcessInfo.processInfo.systemUptime
    if speaker.isSpeaking || now < spokeUntil, SpeechRequest.isEcho(text, of: spoken) { return }
    if speaker.isSpeaking, text.split(separator: " ").count >= 2 || SpeechRequest.control(text) != nil { hush() }
    request.hear(text, final: final, at: now)
    onDraft?(request.text)
  }

  // MARK: Speaking

  func say(_ text: String) {
    guard settings.speaksReplies, !text.isEmpty else { return }
    let words = AVSpeechUtterance(string: String(text.prefix(1_200)))
    words.rate = Float(settings.rate)
    words.voice = settings.voice.isEmpty ? AVSpeechSynthesisVoice(language: AVSpeechSynthesisVoice.currentLanguageCode()) : AVSpeechSynthesisVoice(identifier: settings.voice)
    spoken = text
    speaker.speak(words)
  }
  func hush() { speaker.stopSpeaking(at: .immediate) }
  nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
    Task { @MainActor in self.spokeUntil = ProcessInfo.processInfo.systemUptime + 1.2 }
  }
  nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
    Task { @MainActor in self.spokeUntil = ProcessInfo.processInfo.systemUptime + 0.6 }
  }
}

/// Converts microphone sound for the speech model. Runs on the audio thread.
private final class MicrophoneFeed: @unchecked Sendable {
  let converter: AVAudioConverter
  let mono: AVAudioFormat
  let wanted: AVAudioFormat
  let meter: LoudnessMeter
  let out: AsyncStream<AnalyzerInput>.Continuation
  init(converter: AVAudioConverter, mono: AVAudioFormat, wanted: AVAudioFormat, meter: LoudnessMeter, out: AsyncStream<AnalyzerInput>.Continuation) {
    (self.converter, self.mono, self.wanted, self.meter, self.out) = (converter, mono, wanted, meter, out)
  }
  func take(_ buffer: AVAudioPCMBuffer) {
    guard let source = buffer.floatChannelData,
      let single = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: max(1, buffer.frameLength))
    else { return }
    single.frameLength = buffer.frameLength
    single.floatChannelData![0].update(from: source[0], count: Int(buffer.frameLength))
    meter.measure(single)
    let room = AVAudioFrameCount(Double(buffer.frameLength) * wanted.sampleRate / mono.sampleRate) + 64
    guard let result = AVAudioPCMBuffer(pcmFormat: wanted, frameCapacity: room) else { return }
    var given = false
    var error: NSError?
    converter.convert(to: result, error: &error) { _, status in
      status.pointee = given ? .noDataNow : .haveData
      defer { given = true }
      return given ? nil : single
    }
    if error == nil, result.frameLength > 0 { out.yield(AnalyzerInput(buffer: result)) }
  }
}

enum Speech {
  /// The language to listen for: the one asked for, or the Mac's own when that's empty.
  static func locale(_ language: String) async throws -> Locale {
    guard SpeechTranscriber.isAvailable else { throw Problem("This Mac can't turn speech into text. You can still type or dictate.") }
    let wanted = language.isEmpty ? Locale.current : Locale(identifier: language)
    if let exact = await SpeechTranscriber.supportedLocale(equivalentTo: wanted) { return exact }
    let code = wanted.language.languageCode
    if let same = await SpeechTranscriber.supportedLocales.first(where: { $0.language.languageCode == code }) { return same }
    throw Problem("Speech isn't available in \(wanted.localizedString(forIdentifier: wanted.identifier) ?? wanted.identifier).")
  }
  static func languages() async -> [Locale] { await SpeechTranscriber.supportedLocales.sorted { $0.identifier < $1.identifier } }
}
