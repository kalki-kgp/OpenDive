// Draws Assets/AppIcon.icns with the app's own flower and arrow shapes. Run Scripts/icon.sh.
import AppKit
import SwiftUI

struct Icon: View {
  var body: some View {
    let plate = RoundedRectangle(cornerRadius: 185, style: .continuous)
    let flower = BloomShape(petals: 6, swell: 0.25, time: 0.4, turn: 0.2)
    ZStack {
      plate.fill(
        LinearGradient(
          colors: [Color(red: 0.16, green: 0.17, blue: 0.42), Color(red: 0.05, green: 0.06, blue: 0.2)], startPoint: .top, endPoint: .bottom))
      plate.strokeBorder(.white.opacity(0.16), lineWidth: 4)
      ZStack {
        flower.fill(
          LinearGradient(
            colors: [Color(red: 0.55, green: 0.9, blue: 1), Color(red: 0.17, green: 0.58, blue: 0.98), Color(red: 0.1, green: 0.28, blue: 0.92)],
            startPoint: .topLeading, endPoint: .bottomTrailing))
        flower.stroke(.white.opacity(0.85), lineWidth: 34).blur(radius: 22).clipShape(flower)
      }
      .frame(width: 600, height: 600).shadow(color: .black.opacity(0.45), radius: 30, y: 18)
      ArrowShape().fill(Color(red: 0.03, green: 0.08, blue: 0.24)).frame(width: 190, height: 200).offset(x: 12, y: 14)
    }
    .frame(width: 824, height: 824).padding(100)
  }
}

@main struct Draw {
  @MainActor static func main() throws {
    let folder = URL(filePath: CommandLine.arguments[1], directoryHint: .isDirectory)
    for size in [16, 32, 128, 256, 512] {
      for scale in [1, 2] {
        let renderer = ImageRenderer(content: Icon())
        renderer.scale = Double(size * scale) / 1024
        let image = NSBitmapImageRep(cgImage: renderer.cgImage!)
        let name = "icon_\(size)x\(size)\(scale == 2 ? "@2x" : "").png"
        try image.representation(using: .png, properties: [:])!.write(to: folder.appending(path: name))
      }
    }
  }
}
