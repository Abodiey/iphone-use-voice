// Adapted from the MIT-licensed VoiceGlowKit driver by Jakub Antalik.
// See VoiceGlowKit-LICENSE.txt. Uses Mobile Dive's existing peak meter.
// This type has no audio session, sample buffer or capture dependencies.
import Foundation

struct VoiceLightFrame {
    var elapsed = 0.2
    var amplitude = 0.0
    var flow = 1.0
}

/// One instance per animated surface. The timeline samples this driver locally
/// so that a frame never invalidates the rest of FlightView.
final class VoiceLight {
    private var frame = VoiceLightFrame()
    private var lastTime: Double?

    func sample(time: Double, level: Double, live: Bool, paused: Bool, reduced: Bool) -> VoiceLightFrame {
        if reduced {
            lastTime = nil
            return VoiceLightFrame(amplitude: live ? 0.46 : 0)
        }
        if paused {
            lastTime = nil
            return frame
        }
        let dt = lastTime.map { min(0.067, max(0, time - $0)) } ?? 1.0 / 30
        lastTime = time
        // Call.level is log-normalized and already holds short peaks. Bring it
        // back toward a power curve before VoiceGlowKit's soft saturation.
        let raw = min(1, max(0, level))
        let target = live ? Self.shape(raw * raw * 0.82, 0.028) : 0
        frame.amplitude = Self.follow(frame.amplitude, target, dt, 0.078, 0.26)
        frame.elapsed += dt * (live ? 1.12 : 0.70)
        // Integrate the speed. Multiplying wall time by a changing level makes
        // the ribbons jump on every syllable in long sessions.
        frame.flow += dt * (live ? 0.24 + frame.amplitude * 1.56 : 0.09)
        return frame
    }

    /// Noise gate then soft saturation, so a shout rounds off instead of clipping.
    static func shape(_ raw: Double, _ threshold: Double) -> Double {
        if raw <= threshold { return 0 }
        let t = (raw - threshold) / max(0.001, 1 - threshold)
        return min(1, max(0, (1 - exp(-3 * t)) / (1 - exp(-3))))
    }

    /// One-pole follower: fast up (attack), slow down (release).
    static func follow(_ prev: Double, _ target: Double, _ dt: Double, _ attack: Double, _ release: Double) -> Double {
        let tau = target > prev ? attack : release
        let a = 1 - exp(-dt / max(0.001, tau))
        return prev + (target - prev) * a
    }
}
