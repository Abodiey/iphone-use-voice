import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

@main
struct AgentWidgetBundle: WidgetBundle {
    var body: some Widget {
        AgentLiveActivity()
    }
}

struct AgentLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: AgentActivityAttributes.self) { context in
            HStack(spacing: 14) {
                SkydiveLiveBadge(size: 44, active: context.state.running || context.state.listening)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text("iPhone Use").font(.headline)
                        StatusText(context: context)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    if !context.state.line.isEmpty {
                        Text(context.state.line)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    } else if !context.state.prompt.isEmpty {
                        Text(context.state.prompt)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 4)
                if context.state.running {
                    StopButton(context: context)
                } else {
                    VoiceBars(active: context.state.listening)
                }
            }
            .padding(16)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    SkydiveLiveBadge(size: 36, active: context.state.running || context.state.listening)
                }
                DynamicIslandExpandedRegion(.center) {
                    VStack(spacing: 2) {
                        Text("iPhone Use").font(.headline)
                        StatusText(context: context)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    if context.state.running {
                        StopButton(context: context)
                    } else {
                        VoiceBars(active: context.state.listening)
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 4) {
                        if !context.state.prompt.isEmpty {
                            Text(context.state.prompt)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                        }
                        Text(context.state.line)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 6)
                    .padding(.bottom, 4)
                }
            } compactLeading: {
                SkydiveCompactLeading(context: context)
            } compactTrailing: {
                if context.state.running || context.state.listening {
                    VoiceBars(active: true)
                } else {
                    Text("Done")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.green)
                }
            } minimal: {
                SkydiveCompactLeading(context: context)
            }
        }
    }
}

private struct SkydiveLiveBadge: View {
    let size: CGFloat
    let active: Bool

    var body: some View {
        ZStack {
            Circle()
                .fill(LinearGradient(
                    colors: active
                        ? [Color(red: 0.07, green: 0.56, blue: 0.98), Color(red: 0.14, green: 0.35, blue: 0.88)]
                        : [Color(red: 0.16, green: 0.75, blue: 0.44), Color(red: 0.09, green: 0.56, blue: 0.32)],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                ))
                .frame(width: size, height: size)
            Image(systemName: active ? "waveform" : "checkmark")
                .font(.system(size: size * 0.44, weight: .bold))
                .foregroundStyle(.white)
        }
    }
}

private struct SkydiveCompactLeading: View {
    let context: ActivityViewContext<AgentActivityAttributes>

    var body: some View {
        if context.state.running || context.state.listening {
            Image(systemName: "waveform")
                .font(.caption.weight(.bold))
                .foregroundStyle(LinearGradient(
                    colors: [Color(red: 0.72, green: 0.98, blue: 1.0), .cyan, .blue],
                    startPoint: .top, endPoint: .bottom
                ))
        } else {
            Image(systemName: "checkmark.circle.fill")
                .font(.caption.weight(.bold))
                .foregroundStyle(.green)
        }
    }
}

private struct StatusText: View {
    let context: ActivityViewContext<AgentActivityAttributes>

    var body: some View {
        if context.state.running {
            Text(context.state.step > 0 ? "Step \(context.state.step)" : "Working")
                .monospacedDigit()
        } else if context.state.listening {
            Text("Listening")
        } else {
            Text("Done")
        }
    }
}

private struct StopButton: View {
    let context: ActivityViewContext<AgentActivityAttributes>

    var body: some View {
        if context.state.running {
            Button(intent: StopAgentIntent()) {
                Image(systemName: "stop.fill")
            }
            .tint(.red)
            .accessibilityLabel("Stop agent")
        }
    }
}

/// Five bars with Skydive's cyan-to-blue gradient while listening/working.
private struct VoiceBars: View {
    let active: Bool
    private let heights: [CGFloat] = [6, 12, 17, 12, 6]

    var body: some View {
        HStack(alignment: .center, spacing: 2) {
            ForEach(heights.indices, id: \.self) { index in
                Capsule()
                    .fill(active
                        ? AnyShapeStyle(LinearGradient(
                            colors: [Color(red: 0.72, green: 0.98, blue: 1.0), .cyan, .blue],
                            startPoint: .top, endPoint: .bottom
                        ))
                        : AnyShapeStyle(Color.secondary.opacity(0.35)))
                    .frame(width: 3, height: active ? heights[index] : 4)
            }
        }
        .frame(width: 24, height: 18, alignment: .center)
        .accessibilityHidden(true)
    }
}
