import SwiftUI

/// A flower made of overlapping circles. Each petal can swell on its own.
struct BloomShape: Shape {
  var petals = 6
  /// How far the petals swell, from 0 to 1.
  var swell = 0.0
  var time = 0.0
  var turn = 0.0
  var animatableData: AnimatablePair<Double, Double> {
    get { AnimatablePair(swell, turn) }
    set { (swell, turn) = (newValue.first, newValue.second) }
  }
  func path(in rect: CGRect) -> Path {
    let full = min(rect.width, rect.height) / 2
    let centre = CGPoint(x: rect.midX, y: rect.midY)
    let wedge = 2 * Double.pi / Double(petals)
    var path = Path()
    let steps = 180
    for i in 0...steps {
      let angle = Double(i) / Double(steps) * 2 * .pi
      let nearest = (angle / wedge).rounded()
      let off = angle - nearest * wedge
      let petal = nearest.truncatingRemainder(dividingBy: Double(petals))
      // Neighbouring petals move out of step, which reads as a voice rather than a pulse.
      let lift = swell * (0.55 + 0.45 * sin(time * 7 + petal * 2.4))
      let (distance, radius) = (0.50 + 0.06 * lift, 0.36 + 0.08 * lift)
      let r = full * (distance * cos(off) + sqrt(max(0, radius * radius - pow(distance * sin(off), 2))))
      let a = angle + turn
      let point = CGPoint(x: centre.x + r * cos(a), y: centre.y + r * sin(a))
      if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
    }
    path.closeSubpath()
    return path
  }
}

/// The arrow OpenDive uses for its own pointer, with the tip at the top left.
struct ArrowShape: Shape {
  func path(in rect: CGRect) -> Path {
    func p(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: rect.minX + x * rect.width, y: rect.minY + y * rect.height) }
    var path = Path()
    path.move(to: p(0.06, 0.04))
    path.addLine(to: p(0.94, 0.42))
    path.addQuadCurve(to: p(0.93, 0.52), control: p(1.02, 0.47))
    path.addLine(to: p(0.57, 0.62))
    path.addLine(to: p(0.43, 0.96))
    path.addQuadCurve(to: p(0.33, 0.95), control: p(0.38, 1.04))
    path.closeSubpath()
    return path
  }
}

/// The flower shown while listening, speaking or thinking.
struct Bloom: View {
  var meter: LoudnessMeter?
  var isThinking = false
  var isQuiet = false
  var size = 92.0
  var motion = true
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var began = Date.now

  var body: some View {
    let moves = motion && !reduceMotion && !isQuiet
    TimelineView(.animation(minimumInterval: 1 / 60, paused: !moves)) { context in
      let time = moves ? context.date.timeIntervalSince(began) : 0
      let level = moves ? Double(meter?.value ?? 0) : 0
      let shape = BloomShape(swell: max(level, isThinking ? 0.35 : 0.06), time: time, turn: isThinking ? time * 0.9 : sin(time * 0.35) * 0.18)
      ZStack {
        shape.fill(isQuiet ? AnyShapeStyle(.gray.gradient) : AnyShapeStyle(paint(time, level)))
        // A bright rim, fading towards the middle, so it reads as a lit solid.
        shape.stroke(.white.opacity(0.75), lineWidth: size * 0.07).blur(radius: size * 0.045).clipShape(shape)
        shape.stroke(.white.opacity(0.35), lineWidth: 0.8)
        ArrowShape().fill(Color(red: 0.03, green: 0.14, blue: 0.27).opacity(0.85))
          .frame(width: size * 0.3, height: size * 0.32).offset(x: size * 0.015, y: size * 0.02)
      }
      .frame(width: size, height: size)
      .scaleEffect(1 + level * 0.07)
      .shadow(color: .black.opacity(0.3), radius: size * 0.1, y: size * 0.05)
    }
  }
  private func paint(_ time: Double, _ level: Double) -> MeshGradient {
    let (a, b) = (Float(sin(time * 0.8) * 0.14), Float(cos(time * 0.6) * 0.14))
    let lift = Float(level) * 0.1
    let sky = Color(red: 0.42, green: 0.82, blue: 0.97)
    let blue = Color(red: 0.16, green: 0.58, blue: 0.96)
    let deep = Color(red: 0.07, green: 0.34, blue: 0.92)
    return MeshGradient(
      width: 3, height: 3,
      points: [[0, 0], [0.5, 0], [1, 0], [0, 0.5], [0.5 + a, 0.5 + b - lift], [1, 0.5], [0, 1], [0.5, 1], [1, 1]],
      colors: [sky, sky, sky, sky, blue, sky, blue, deep, blue])
  }
}

/// Bars that follow the microphone, for the button.
struct VoiceBars: View {
  let meter: LoudnessMeter
  var body: some View {
    TimelineView(.animation(minimumInterval: 1 / 30)) { context in
      let level = Double(meter.value)
      let time = context.date.timeIntervalSinceReferenceDate
      HStack(spacing: 2.5) {
        ForEach(0..<5, id: \.self) { i in
          let wave = 0.5 + 0.5 * sin(time * 9 + Double(i) * 1.3)
          Capsule().frame(width: 2.5, height: 4 + 14 * level * (0.45 + 0.55 * wave))
        }
      }.frame(width: 24, height: 20)
    }
  }
}
