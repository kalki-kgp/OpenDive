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
  /// The most one job may cost, in dollars. Zero means no limit.
  var costLimit = 0.0
  /// Apps left out of every picture, by bundle identifier.
  var hiddenApps: Set<String> = []
  /// Put the pointer back where it was once a job ends.
  var returnsPointer = true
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
  /// Other Macs this one is paired with, and the one being worked on now.
  var remotes: [RemoteMac] = []
  var remote: UUID?
  /// Let a paired Mac see and use this one.
  var allowsRemote = false

  var limits: MemoryLimits { MemoryLimits(notesPerTask: notesPerTask, wordsPerNote: wordsPerNote, memoryWords: memoryWords) }

  /// Reads saved settings one by one over the standard ones. A setting added in an update takes its
  /// standard value, and one that can't be read never loses the rest.
  static func read(_ data: Data) -> Preferences {
    typealias Object = [String: Any]
    func object(_ value: some Encodable) -> Object {
      (try? JSONEncoder().encode(value)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? Object } ?? [:]
    }
    func decode<T: Decodable>(_ type: T.Type, _ value: Object) -> T? {
      (try? JSONSerialization.data(withJSONObject: value)).flatMap { try? JSONDecoder().decode(type, from: $0) }
    }
    var result = Preferences()
    guard let saved = try? JSONSerialization.jsonObject(with: data) as? Object else { return result }
    var good = object(result)
    for (key, value) in saved where key != "connections" {
      var next = good
      if let group = value as? Object, let standard = good[key] as? Object {
        next[key] = standard.merging(group) { $1 }
      } else {
        next[key] = value
      }
      if decode(Preferences.self, next) != nil { good = next }
    }
    result = decode(Preferences.self, good) ?? result
    let blank = object(Connection(name: ""))
    result.connections = (saved["connections"] as? [Object] ?? []).compactMap { decode(Connection.self, blank.merging($0) { $1 }) }
    return result
  }

  private static let key = "preferences"
  static func load(_ defaults: UserDefaults = .standard) -> Preferences {
    defaults.data(forKey: key).map(read) ?? Preferences()
  }
  func save(_ defaults: UserDefaults = .standard) {
    if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.key) }
  }
}
