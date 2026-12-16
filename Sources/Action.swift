import CoreGraphics
import Foundation

/// A problem worth showing to the user or sending back to the model, in plain words.
struct Problem: LocalizedError, Equatable {
  let text: String
  /// The line wasn't a command at all, so the model was probably just talking.
  var isProse = false
  init(_ text: String, isProse: Bool = false) { (self.text, self.isProse) = (text, isProse) }
  var errorDescription: String? { text }
}

/// A position in the model's own units. `PictureSpace` turns it into display points.
struct Spot: Equatable, Codable {
  var x: Double
  var y: Double
  var relativeX = false
  var relativeY = false
  /// The control meant, by the name the app gives it. Its place is looked up when the step runs.
  var name: String?
  var isRelative: Bool { relativeX || relativeY }
}

enum MouseButton: String, CaseIterable, Codable { case left, right, middle }

/// Keys pressed together, such as cmd+shift+s.
struct Chord: Equatable, Codable {
  enum Modifier: String, CaseIterable, Codable { case cmd, shift, option, control, fn }
  var modifiers: Set<Modifier> = []
  /// Empty when only modifiers are named, as in `hold shift`.
  var key = ""
}

enum TaskState: String, CaseIterable, Codable { case active, queued, done }
enum StopReason: String, CaseIterable, Codable { case success, paused, quit, crashed }

enum TaskAction: Equatable, Codable {
  case new(String)
  case title(Int, String)
  case activate(Int)
  case queue(Int)
  case stop(Int, StopReason)
  case list(TaskState?, text: String?)
  case show(Int)
}

enum FileAction: Equatable, Codable {
  case list(String)
  case write(String, String)
  case append(String, String)
  case read(String, offset: Int, limit: Int?)
  case search(String, String)
  case patch(String)
}

struct HistoryQuery: Equatable, Codable {
  var window: Int?
  var task: Int?
  var role: String?
  var text: String?
  var limit = 20
  var newestFirst = true
}

enum HistoryAction: Equatable, Codable {
  case windows(limit: Int)
  case items(HistoryQuery)
  case item(Int)
}

enum CanvasAction: Equatable, Codable {
  case open(String, title: String?)
  case close(String)
  case list
}

/// One thing the model can do. Each comes from one line of its reply (see `ActionParser`).
enum Action: Equatable, Codable {
  // Pointer
  case move(Spot, speed: Double?)
  case angle(Double)
  case scroll(dy: Double, dx: Double)
  case click(MouseButton, at: Spot?, count: Int)
  case holdButton(MouseButton)
  /// Press, move and let go, all in one.
  case drag(Spot, to: Spot)
  /// Show the click target for a moment before clicking it, so the user can stop it.
  case confirm(milliseconds: Double, at: Spot)
  case cancelConfirm
  // Keyboard
  case press(Chord)
  case hold(Chord)
  case hotkey(SystemHotkey)
  case text(String)
  case release
  // Time
  case sleep(milliseconds: Double)
  case wait(until: Double)
  // Drawing
  case draw(Mark, canvas: String?)
  case erase(id: String, canvas: String?)
  case clear(canvas: String?)
  case canvas(CanvasAction)
  case ink(InkAction)
  /// The next words of a `text` command that is still being written.
  case moreText(String)
  // Work
  case open(String)
  /// Look at, and act on, another display.
  case display(Int)
  case task(TaskAction)
  case files(FileAction)
  case history(HistoryAction)
  case contextLeft
  case newContext
  // Talking to the user
  case say(String)
  case status(String)
  case done(String?)

  /// What the action touches. Input is paused per scope while the user is using that device.
  enum Scope { case pointer, button, keyboard, drawing, passive }
  var scope: Scope {
    switch self {
    case .move, .angle, .scroll: .pointer
    case .click, .holdButton, .drag, .confirm: .button
    case .press, .hold, .hotkey, .text, .moreText, .open: .keyboard
    case .draw, .erase, .clear, .canvas, .ink: .drawing
    default: .passive
    }
  }
  /// Changes the picture without touching an app, so the result should be checked too.
  var needsALook: Bool {
    switch self {
    case .draw, .erase, .ink, .display, .canvas(.open): true
    default: false
    }
  }
  /// Uses a position taken from the picture, rather than a name or the pointer's own place.
  var usesPicture: Bool {
    switch self {
    case .move(let spot, _), .click(_, let spot?, _), .confirm(_, let spot): spot.name == nil && !spot.isRelative
    case .drag(let start, let end): start.name == nil || end.name == nil
    default: false
    }
  }
  /// Whether the action changes something outside OpenDive.
  var touchesMac: Bool { scope == .pointer || scope == .button || scope == .keyboard }
}

/// macOS's own shortcuts, by their number in the system's hot key table. Looking them up there
/// respects whatever keys the user assigned.
enum SystemHotkey: String, CaseIterable, Codable {
  case focusMenuBar = "focus_menu_bar"
  case focusDock = "focus_dock"
  case focusNextWindow = "focus_next_window"
  case focusToolbar = "focus_toolbar"
  case focusFloatingWindow = "focus_floating_window"
  case fullKeyboardAccess = "toggle_full_keyboard_access"
  case focusNextControl = "focus_next_control"
  case toggleZoom = "toggle_zoom"
  case zoomIn = "zoom_in"
  case zoomOut = "zoom_out"
  case invertScreen = "invert_screen"
  case zoomSmoothing = "toggle_zoom_smoothing"
  case increaseContrast = "increase_contrast"
  case decreaseContrast = "decrease_contrast"
  case focusAppWindow = "focus_application_window"
  case screenshot
  case screenshotToClipboard = "screenshot_to_clipboard"
  case screenshotRegion = "screenshot_region"
  case screenshotRegionToClipboard = "screenshot_region_to_clipboard"
  case missionControl = "mission_control"
  case appWindows = "application_windows"
  case showDesktop = "show_desktop"
  case characterViewer = "character_viewer"
  case dockAutohide = "toggle_dock_autohide"
  case focusStatusItems = "focus_status_items"
  case voiceOver = "toggle_voice_over"
  case previousInputSource = "previous_input_source"
  case nextInputSource = "next_input_source"
  case spotlight
  case spotlightWindow = "spotlight_window"
  case lookUpWord = "look_up_word"
  case spaceLeft = "space_left"
  case spaceRight = "space_right"
  case help

  var number: Int32 {
    switch self {
    case .focusMenuBar: 7
    case .focusDock: 8
    case .focusNextWindow: 9
    case .focusToolbar: 10
    case .focusFloatingWindow: 11
    case .fullKeyboardAccess: 12
    case .focusNextControl: 13
    case .toggleZoom: 15
    case .zoomIn: 17
    case .zoomOut: 19
    case .invertScreen: 21
    case .zoomSmoothing: 23
    case .increaseContrast: 25
    case .decreaseContrast: 26
    case .focusAppWindow: 27
    case .screenshot: 28
    case .screenshotToClipboard: 29
    case .screenshotRegion: 30
    case .screenshotRegionToClipboard: 31
    case .missionControl: 32
    case .appWindows: 33
    case .showDesktop: 36
    case .characterViewer: 50
    case .dockAutohide: 52
    case .focusStatusItems: 57
    case .voiceOver: 59
    case .previousInputSource: 60
    case .nextInputSource: 61
    case .spotlight: 64
    case .spotlightWindow: 65
    case .lookUpWord: 70
    case .spaceLeft: 79
    case .spaceRight: 81
    case .help: 98
    }
  }
}
