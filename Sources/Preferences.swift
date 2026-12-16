import Carbon
import Foundation

enum SafetyMode: String, Codable, CaseIterable {
  /// Nothing is checked. For testing.
  case off
  /// Risky steps wait for the user.
  case ask
  /// A model looks at risky steps first, and the user decides when it blocks one.
  case review
}

struct VoiceSettings: Codable, Equatable {
  var speaksReplies = true
  var sounds = true
  /// Silence that ends a request, in seconds.
  var pause = 0.8
  /// Filters OpenDive's own voice out of the microphone.
  var cancelsEcho = true
  var language = ""
  var voice = ""
  var rate = 0.52
  var startsWithVoice = false
}

struct RecordingSettings: Codable, Equatable {
  var saves = false
  var includesMicrophone = false
  var includesSound = false
  var folder = "~/Movies/OpenDive"
  /// Start a new file after this many minutes. Zero keeps one file per job.
  var splitMinutes = 0.0
  /// Keep recording this long after a job ends, in seconds.
  var trailingSeconds = 2.0
}

/// How the pointer looks while OpenDive is using it.
enum PointerStyle: String, Codable, CaseIterable {
  case system, rings, black, bloom
}

/// How quickly the voice flower follows the sound.
enum BloomResponse: String, Codable, CaseIterable {
  case calm, natural, quick
  var rise: Float { self == .calm ? 0.35 : self == .natural ? 0.6 : 0.85 }
  var fall: Float { self == .calm ? 0.09 : self == .natural ? 0.18 : 0.38 }
}

struct DrawingSettings: Codable, Equatable {
  var smooths = true
  /// 1 is the pace the model asked for.
  var speed = 1.0
}

enum Dock: String, Codable, CaseIterable { case left, center, right }

/// A global shortcut as macOS stores it.
struct KeyCombo: Codable, Equatable {
  var code: UInt32
  var modifiers: UInt32
  static let show = KeyCombo(code: UInt32(kVK_Space), modifiers: UInt32(controlKey))
  static let stop = KeyCombo(code: UInt32(kVK_ANSI_Period), modifiers: UInt32(cmdKey | shiftKey))
}

/// Everything in Settings. Saved as one value, so a new field just takes its default.
struct Preferences: Codable, Equatable {
  var connections: [Connection] = []
  var selected: UUID?
  var desktop = Desktop.Settings()
  var quiet = QuietPeriods()
  var video = VideoSettings()
  var voice = VoiceSettings()
  var recording = RecordingSettings()
  var safety = SafetyMode.off
  /// The connection that reviews risky steps. The main one when empty.
  var reviewer: UUID?
  var instructions = ""
  var saveFolder = "~/Documents/OpenDive"
  var maxSteps = 60
  /// Look once more before saying a job is finished.
  var checksResult = true
  /// Start a new context window when this much of it is used, in percent.
  var contextLimit = 70
  var disabledTools: Set<String> = []
  var notesPerTask = 20
  var wordsPerNote = 2_000
  var memoryWords = 4_000
  /// Finished tasks and history are removed after this many days. Zero keeps them.
  var keepDays = 30
  var showShortcut = KeyCombo.show
  var stopShortcut = KeyCombo.stop
  var topOffset = 12.0
  var dock = Dock.center
  var pointerStyle = PointerStyle.black
  var bloom = BloomResponse.natural
  var drawing = DrawingSettings()
  /// Show each key and click on screen as it happens.
  var showsSteps = false
  /// Hand the keyboard back to the app in front as soon as a request is sent.
  var keepsFocusInApp = true
  var showsInDock = false
  var keepsWorkingWhenHidden = true
  var motion = true
  var loadsModelAtLaunch = false
  var finishedSetup = false

  var connection: Connection? { connections.first { $0.id == selected } ?? connections.first }
  var limits: MemoryLimits { MemoryLimits(notesPerTask: notesPerTask, wordsPerNote: wordsPerNote, memoryWords: memoryWords) }

  init() {}
  /// Reads old settings field by field, so one added or changed setting never loses the rest.
  init(from decoder: Decoder) throws {
    self.init()
    let saved = try decoder.container(keyedBy: CodingKeys.self)
    func read<T: Decodable>(_ key: CodingKeys, _ path: WritableKeyPath<Preferences, T>) {
      if let value = try? saved.decodeIfPresent(T.self, forKey: key) { self[keyPath: path] = value }
    }
    read(.connections, \.connections)
    read(.selected, \.selected)
    read(.desktop, \.desktop)
    read(.quiet, \.quiet)
    read(.video, \.video)
    read(.voice, \.voice)
    read(.recording, \.recording)
    read(.safety, \.safety)
    read(.reviewer, \.reviewer)
    read(.instructions, \.instructions)
    read(.saveFolder, \.saveFolder)
    read(.maxSteps, \.maxSteps)
    read(.checksResult, \.checksResult)
    read(.contextLimit, \.contextLimit)
    read(.disabledTools, \.disabledTools)
    read(.notesPerTask, \.notesPerTask)
    read(.wordsPerNote, \.wordsPerNote)
    read(.memoryWords, \.memoryWords)
    read(.keepDays, \.keepDays)
    read(.showShortcut, \.showShortcut)
    read(.stopShortcut, \.stopShortcut)
    read(.topOffset, \.topOffset)
    read(.dock, \.dock)
    read(.pointerStyle, \.pointerStyle)
    read(.bloom, \.bloom)
    read(.drawing, \.drawing)
    read(.showsSteps, \.showsSteps)
    read(.keepsFocusInApp, \.keepsFocusInApp)
    read(.showsInDock, \.showsInDock)
    read(.keepsWorkingWhenHidden, \.keepsWorkingWhenHidden)
    read(.motion, \.motion)
    read(.loadsModelAtLaunch, \.loadsModelAtLaunch)
    read(.finishedSetup, \.finishedSetup)
  }

  private static let key = "preferences"
  static func load(_ defaults: UserDefaults = .standard) -> Preferences {
    guard let data = defaults.data(forKey: key), let saved = try? JSONDecoder().decode(Preferences.self, from: data)
    else { return Preferences() }
    return saved
  }
  func save(_ defaults: UserDefaults = .standard) {
    if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.key) }
  }
}
