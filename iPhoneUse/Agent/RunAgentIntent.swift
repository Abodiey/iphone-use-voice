import AppIntents

// Shortcuts / Siri entry point: same as typing the prompt and tapping Run.
// Opens the app because starting a Live Activity and the tunnel need the foreground.
struct RunAgentIntent: AppIntent {
    static let title: LocalizedStringResource = "Run Agent"
    static let description = IntentDescription("Let the agent control this iPhone to do a task.")
    static let openAppWhenRun = true

    @Parameter(title: "Prompt", requestValueDialog: "What should I do?")
    var prompt: String

    @MainActor
    func perform() async throws -> some IntentResult {
        PhoneAgent.shared.run(prompt: prompt)
        return .result()
    }
}

// Typed steering while a run is active: add this action to a Shortcut (for
// example Ask for Input -> Steer Agent, on Back Tap or the Action Button). It
// stays in the target app instead of foregrounding iPhone Use.
struct SteerAgentIntent: AppIntent {
    static let title: LocalizedStringResource = "Steer Agent"
    static let description = IntentDescription("Send typed text to the running agent without opening the app.")
    static let openAppWhenRun = false

    @Parameter(title: "Message", requestValueDialog: "What should the agent do?")
    var message: String

    @MainActor
    func perform() async throws -> some IntentResult {
        PhoneAgent.shared.steer(message)
        return .result()
    }
}

struct AgentShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: RunAgentIntent(),
            phrases: [
                "Run \(.applicationName) agent",
                "Ask \(.applicationName)",
            ],
            shortTitle: "Run Agent",
            systemImageName: "sparkles"
        )
        AppShortcut(
            intent: StartHandsFreeIntent(),
            phrases: [
                "Talk to \(.applicationName)",
                "Start hands-free \(.applicationName)",
            ],
            shortTitle: "Talk Hands-Free",
            systemImageName: "waveform"
        )
    }
}
