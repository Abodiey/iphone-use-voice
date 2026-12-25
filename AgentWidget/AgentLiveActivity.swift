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
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    Label("iPhone Use", systemImage: "sparkles")
                        .font(.caption.bold())
                        .foregroundStyle(.secondary)
                    Spacer()
                    StatusText(context: context)
                        .font(.caption.bold())
                    StopButton(context: context)
                }
                Text(context.state.prompt)
                    .font(.headline)
                    .lineLimit(2)
                HStack(alignment: .top, spacing: 8) {
                    VoiceBars(active: context.state.running || context.state.listening)
                    Text(context.state.line)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }
            }
            .padding()
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label("iPhone Use", systemImage: "sparkles")
                        .font(.headline)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    HStack {
                        StatusText(context: context)
                            .font(.headline)
                        StopButton(context: context)
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(context.state.prompt)
                            .font(.subheadline.bold())
                            .lineLimit(1)
                        HStack(alignment: .top, spacing: 8) {
                            VoiceBars(active: context.state.running || context.state.listening)
                            Text(context.state.line)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(3)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } compactLeading: {
                Image(systemName: compactIcon(context))
                    .foregroundStyle(compactTint(context))
            } compactTrailing: {
                Text(compactText(context))
                    .font(.caption2)
                    .lineLimit(1)
                    .frame(maxWidth: 56)
            } minimal: {
                Image(systemName: "waveform")
            }
        }
    }
}

private func compactIcon(_ context: ActivityViewContext<AgentActivityAttributes>) -> String {
    if context.state.running { return "waveform" }
    if context.state.listening { return "mic.fill" }
    return "checkmark"
}

private func compactTint(_ context: ActivityViewContext<AgentActivityAttributes>) -> Color {
    if context.state.running || context.state.listening { return .orange }
    return .green
}

private func compactText(_ context: ActivityViewContext<AgentActivityAttributes>) -> String {
    if context.state.running { return compactLine(context.state.line) }
    if context.state.listening { return "Listening" }
    return "Done"
}

private func compactLine(_ line: String) -> String {
    let clean = line.trimmingCharacters(in: .whitespacesAndNewlines)
    if clean.isEmpty { return "…" }
    return String(clean.prefix(12)) + (clean.count > 12 ? "…" : "")
}

private struct StatusText: View {
    let context: ActivityViewContext<AgentActivityAttributes>

    var body: some View {
        if context.state.running {
            Text("Step \(context.state.step)")
                .monospacedDigit()
        } else if context.state.listening {
            Text("Listening")
        } else {
            Text("Finished")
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

/// Five little bars, orange while the agent is working / listening.
private struct VoiceBars: View {
    let active: Bool
    private let heights: [CGFloat] = [6, 11, 16, 11, 6]

    var body: some View {
        HStack(alignment: .center, spacing: 2) {
            ForEach(heights.indices, id: \.self) { index in
                Capsule()
                    .fill(active ? Color.orange : Color.secondary.opacity(0.35))
                    .frame(width: 2.5, height: active ? heights[index] : 4)
            }
        }
        .frame(height: 18, alignment: .center)
        .accessibilityHidden(true)
    }
}
