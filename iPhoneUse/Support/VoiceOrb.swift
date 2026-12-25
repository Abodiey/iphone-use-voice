/* Mobile Dive by PallavAg · see MobileDive-LICENSE.txt */
import SwiftUI

struct VoiceOrb: View {
    let level: Double
    let live: Bool
    let paused: Bool
    var interrupted = false

    @Environment(\.displayScale) private var scale

    var body: some View {
        artwork
            .aspectRatio(1, contentMode: .fit)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Microphone level")
            .accessibilityValue("\(Int(level * 100)) percent")
            .accessibilityHidden(!live)
    }

    @ViewBuilder private var artwork: some View {
        LightTimeline(level: level, live: live, paused: paused) { light in
            GeometryReader { space in
                Color.white.colorEffect(
                    ShaderLibrary.diveOrb(.float(max(1, space.size.width)), .float(light.elapsed),
                        .float(light.amplitude), .float(live ? 1 : interrupted ? -1 : 0),
                        .float(light.flow), .float(scale))
                )
            }
        }
    }
}

private struct LightTimeline<Content: View>: View {
    let level: Double
    let live: Bool
    let paused: Bool
    @ViewBuilder let content: (VoiceLightFrame) -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var phase
    @State private var driver = VoiceLight()

    var body: some View {
        let still = paused || phase != .active
        TimelineView(.animation(minimumInterval: 1.0 / (live ? 30 : 24), paused: reduceMotion || still)) { tick in
            content(driver.sample(time: tick.date.timeIntervalSinceReferenceDate, level: level,
                                  live: live, paused: still, reduced: reduceMotion))
        }
    }
}

/// Pal Chat's VoiceGlowKit mobile preset. Restrict the render area to the
/// lower display, take levels from Solo, and stop the clock behind sheets.
struct VoiceEdge: View {
    let level: Double
    let paused: Bool
    @State private var engine = VoiceGlowEngine()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var phase
    @Environment(\.colorScheme) private var colorScheme

    // Preserve the mobile preset's curved band and multicolour wash.
    // The cool palette keeps the light close to the small lens.
    private static let options: VoiceGlowOptions = {
        var options = VoiceGlowOptions()
        options.hueRange = 16
        options.colors = [
            .init(224, 83, 180), .init(48, 185, 255), .init(151, 93, 255),
            .init(41, 219, 152), .init(67, 113, 255), .init(81, 103, 255), .init(49, 205, 192)
        ]
        return options
    }()

    var body: some View {
        GeometryReader { screen in
            let height = min(562, screen.size.height * 0.62)
            let size = CGSize(width: screen.size.width, height: height)
            let still = paused || phase != .active
            TimelineView(.animation(minimumInterval: 1.0/30, paused: still || reduceMotion)) { tick in
                let dark = colorScheme == .dark
                let config = VoiceGlowConfig(type: .mobile, options: Self.options, dark: dark,
                                             colorVariant: .colorful, cornerRadius: 55, reducedMotion: reduceMotion)
                let frame = render(at: tick.date, size: size, config: config)
                VoiceGlowLayers(frame: frame, config: config, size: size)
            }
            .frame(width: size.width, height: height)
            .mask(LinearGradient(stops: [.init(color: .clear, location: 0),
                                         .init(color: .black, location: 0.24)], startPoint: .top, endPoint: .bottom))
            .frame(maxHeight: .infinity, alignment: .bottom)
        }
        .allowsHitTesting(false).accessibilityHidden(true)
    }

    private func render(at date: Date, size: CGSize, config: VoiceGlowConfig) -> VoiceGlowFrame {
        // Solo supplies a peak instead of an RMS meter. Reduce Motion
        // uses one fixed pose and never advances the hue or the band.
        let gain = max(0, min(1, level))
        let input = VoiceGlowInput(level: gain * gain * 0.92, bands: nil,
                                   motion: .rest, active: true, mood: nil)
        if reduceMotion { return Self.stillFrame(dark: config.dark) }
        return engine.step(time: date.timeIntervalSinceReferenceDate, input: input, config: config, size: size)
    }

    private static func stillFrame(dark: Bool) -> VoiceGlowFrame {
        let model = VoiceGlowEngine()
        let config = VoiceGlowConfig(type: .mobile, options: options, dark: dark,
                                     colorVariant: .colorful, cornerRadius: 55, reducedMotion: true)
        let input = VoiceGlowInput(level: 0.26, bands: nil, motion: .rest, active: true, mood: nil)
        var frame = VoiceGlowFrame()
        for n in 0..<20 {
            frame = model.step(time: Double(n)/20, input: input, config: config, size: CGSize(width: 390, height: 490))
        }
        return frame
    }
}
