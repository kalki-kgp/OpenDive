import AVFoundation
import Accelerate

/// Loudness of the microphone from 0 to 1, quick to rise and slow to fall so it looks natural.
final class LoudnessMeter: @unchecked Sendable {
  private let lock = NSLock()
  private var level: Float = 0
  var response = BloomResponse.natural
  var value: Float { lock.withLock { level } }
  func reset() { lock.withLock { level = 0 } }
  func measure(_ buffer: AVAudioPCMBuffer) {
    guard let samples = buffer.floatChannelData, buffer.frameLength > 0 else { return }
    var rms: Float = 0
    vDSP_rmsqv(samples[0], 1, &rms, vDSP_Length(buffer.frameLength))
    let loud = min(1, max(0, (20 * log10(max(rms, 0.000_01)) + 52) / 38))
    lock.withLock { level += (loud - level) * (loud > level ? response.rise : response.fall) }
  }
}

/// How quickly the voice flower follows the sound.
enum BloomResponse: String, Codable, CaseIterable {
  case calm, natural, quick
  var rise: Float { self == .calm ? 0.35 : self == .natural ? 0.6 : 0.85 }
  var fall: Float { self == .calm ? 0.09 : self == .natural ? 0.18 : 0.38 }
}
