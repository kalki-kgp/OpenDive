import Foundation

/// A colour by name, #RRGGBB or #RRGGBBAA.
struct Tint: Equatable, Codable {
  var red: Double
  var green: Double
  var blue: Double
  var alpha = 1.0

  static let names: [String: UInt32] = [
    "red": 0xFF453A, "orange": 0xFF9F0A, "yellow": 0xFFD60A, "green": 0x32D74B, "mint": 0x66D4CF,
    "teal": 0x40C8E0, "cyan": 0x64D2FF, "blue": 0x0A84FF, "indigo": 0x5E5CE6, "purple": 0xBF5AF2,
    "pink": 0xFF375F, "brown": 0xAC8E68, "white": 0xFFFFFF, "gray": 0x98989D, "black": 0x000000,
  ]

  init?(_ text: String) {
    let name = text.lowercased()
    if let hex = Self.names[name] {
      self.init(hex: hex)
      return
    }
    guard name.hasPrefix("#"), name.count == 7 || name.count == 9,
      let value = UInt32(name.dropFirst(), radix: 16)
    else { return nil }
    if name.count == 7 {
      self.init(hex: value)
    } else {
      self.init(hex: value >> 8)
      alpha = Double(value & 255) / 255
    }
  }
  init(hex: UInt32) {
    red = Double(hex >> 16 & 255) / 255
    green = Double(hex >> 8 & 255) / 255
    blue = Double(hex & 255) / 255
  }
}

enum TextStyle: String, CaseIterable, Codable {
  case largetitle, title1, title2, title3, headline, body, callout, subheadline, footnote, caption1,
    caption2
  var points: Double {
    switch self {
    case .largetitle: 34
    case .title1: 28
    case .title2: 24
    case .title3: 21
    case .headline: 19
    case .body: 18
    case .callout: 17
    case .subheadline: 16
    case .footnote: 15
    case .caption1: 14
    case .caption2: 12
    }
  }
}

/// A shape or label drawn over the screen or in a canvas window. Positions are in model units.
struct Mark: Equatable, Codable {
  enum Kind: String, CaseIterable, Codable {
    case box, fill, rect, line, circle, arc, polyline, label, platter
  }
  var kind: Kind
  var points: [Spot]
  var radius = 0.0
  var start = 0.0
  var end = 0.0
  var color: Tint?
  var fill: Tint?
  var stroke: Tint?
  var width: Double?
  var corner: Double?
  var id: String?
  var text = ""
  var size: Double?
  var style = TextStyle.body
  var font: String?
  var emphasized = false
}

/// Freehand tools. Each keeps its own colour, size and position between commands.
enum InkTool: String, CaseIterable, Codable {
  case pen, pen2, pen3, pen4, pen5, pen6, pen7, eraser
}

enum InkAction: Equatable, Codable {
  /// Lower the tool if needed and draw through the points. `lift` ends the stroke afterwards.
  case stroke(InkTool, [Spot], color: Tint?, size: Double?, speed: Double?, lift: Bool)
  case move(InkTool, Spot)
  case lift(InkTool)
  /// Handwriting-style text that appears letter by letter.
  case write(String, at: Spot, color: Tint?, size: Double?)
  /// Panel behind written text: a colour, or nil for none.
  case background(Tint?)
  case select([Spot])
  case copySelection
  case cutSelection
  case paste(Spot?)
}

extension InkAction {
  var tool: InkTool? {
    switch self {
    case .move(let tool, _), .lift(let tool), .stroke(let tool, _, _, _, _, _): tool
    default: nil
    }
  }
}
