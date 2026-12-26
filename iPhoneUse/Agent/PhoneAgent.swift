//
//  PhoneAgent.swift
//  iPhoneUse
//
//  Prompt in, then an LLM drives this phone: CoreDevice screenshot -> chat
//  completion tool call -> CoreDevice tap/type/launch, until it calls `done`.
//

import ActivityKit
import AudioToolbox
import Foundation
import ImageIO
import UIKit
import Vision

struct RunRecord: Codable, Identifiable {
    var id = UUID()
    var date: Date
    var prompt: String
    var model: String
    var outcome: String
    var log: String
    var entries: [ChatEntry]? // nil for runs recorded before the chat UI
}

/// One line of the chat: the user's prompt, the agent's words, or a step it took.
struct ChatEntry: Identifiable, Codable {
    enum Kind: String, Codable { case user, assistant, step }
    var id = UUID()
    let kind: Kind
    let text: String
    var thought: String? // a step's reasoning
    var shot: Bool? // a step's screenshot is at `shotURL`
    var touches: [CGPoint]? // where a tap / long press / swipe landed, as fractions of the screenshot

    static let shotsURL = URL.documentsDirectory.appending(path: "shots")
    var shotURL: URL { Self.shotsURL.appending(path: "\(id).jpg") }
}

@MainActor
final class PhoneAgent: ObservableObject {
    static let shared = PhoneAgent()

    @Published var log = ""
    @Published var entries: [ChatEntry] = []
    @Published var isRunning = false
    /// Set while the model waits on `ask_user_question`; the composer answers it.
    @Published private(set) var question: String?
    private var answerWaiter: CheckedContinuation<String, Never>?
    @Published private(set) var history: [RunRecord] = []
    /// Text turns kept across runs so follow-ups do not start from zero.
    @Published private(set) var conversation: [[String: String]] = []
    /// The run in progress, saved to history as it goes so a kill or reinstall mid-run keeps it.
    @Published private(set) var liveRun: RunRecord?
    private var task: Task<Void, Never>?
    private var steeringQueue: [String] = []
    private var activity: Activity<AgentActivityAttributes>?
    private var activityState = AgentActivityAttributes.ContentState(step: 0, line: "Starting", running: true, prompt: "", listening: false)

    private static let historyLimit = 50
    nonisolated(unsafe) private static var liveScreenUnsupported = false
    /// nil = untested, true = instant Cmd+V paste works silently from background, false = use fast tap batch.
    nonisolated(unsafe) private static var pasteVerified: Bool? = nil
    nonisolated private static let logURL = URL.documentsDirectory.appending(path: "agent.log")
    private static let historyURL = URL.documentsDirectory.appending(path: "history.json")
    private static let conversationURL = URL.documentsDirectory.appending(path: "session.json")
    private static let conversationLimit = 6
    private static let conversationTimestampKey = "agentLastConversationAt"
    private static let conversationTTL: TimeInterval = 180

    private init() {
        var loaded = (try? JSONDecoder().decode([RunRecord].self, from: Data(contentsOf: Self.historyURL))) ?? []
        var fixedStuck = false
        for i in loaded.indices where loaded[i].outcome == "running" {
            loaded[i].outcome = "interrupted"
            fixedStuck = true
        }
        history = loaded
        if fixedStuck {
            try? JSONEncoder().encode(history).write(to: Self.historyURL, options: .atomic)
        }
        let lastAt = UserDefaults.standard.double(forKey: Self.conversationTimestampKey)
        if lastAt > 0 && Date().timeIntervalSince1970 - lastAt <= Self.conversationTTL {
            conversation = (try? JSONDecoder().decode([[String: String]].self, from: Data(contentsOf: Self.conversationURL))) ?? []
        } else {
            clearConversation()
        }
    }

    /// `continuing`: append to that earlier chat instead of starting one (a live voice call keeps
    /// all its tasks in one chat). The model still starts fresh each run.
    func run(prompt: String, continuing id: RunRecord.ID? = nil) {
        guard !isRunning else { return }
        let lastAt = UserDefaults.standard.double(forKey: Self.conversationTimestampKey)
        if lastAt == 0 || Date().timeIntervalSince1970 - lastAt > Self.conversationTTL {
            clearConversation()
        }
        isRunning = true
        steeringQueue.removeAll()
        Connection.debugLog("app: v\(AppVersion.display) run started")
        let settings = LLMSettings.shared
        if let id, var earlier = history.first(where: { $0.id == id }) {
            earlier.outcome = "running"
            log = earlier.log
            entries = earlier.entries ?? []
            liveRun = earlier
        } else {
            log = ""
            entries = []
            liveRun = RunRecord(date: .now, prompt: prompt, model: settings.model, outcome: "running", log: "", entries: [])
        }
        saveLiveRun()
        startKeepAlive()
        ensureActivity(prompt: prompt)
        task = Task { [weak self] in
            guard let self else { return }
            let outcome: String
            if let problem = settings.problem {
                outcome = "error: \(problem)"
            } else {
                await Connection.shared.connect()
                if case .failed(let message) = Connection.shared.step {
                    outcome = "error: not connected: \(message)"
                } else if let config = settings.config {
                    DeviceSession.shared.startHeartbeat()
                    let previous = self.conversation
                    outcome = await self.loop(prompt: prompt, config: config, previous: previous) // nonisolated: runs off the main actor
                    DeviceSession.shared.stopHeartbeat()
                } else {
                    outcome = "error: invalid settings"
                }
            }
            await say(outcome, as: .assistant, text: outcome.hasPrefix("done: ") ? String(outcome.dropFirst(6)) : outcome)
            self.recordConversation(prompt: prompt, outcome: outcome)
            saveLiveRun(outcome: outcome)
            liveRun = nil
            // Pop on success, triple "nope" on failure; the user already knows when they hit Stop.
            if !Task.isCancelled { AudioServicesPlaySystemSound(outcome.hasPrefix("done: ") ? 1520 : 1521) }
            stopKeepAlive()
            isRunning = false
            finishActivity(outcome: outcome)
        }
    }

    func stop() {
        task?.cancel()
        answer("")
    }

    func answer(_ text: String) {
        question = nil
        answerWaiter?.resume(returning: text)
        answerWaiter = nil
    }

    /// Mid-run typed or spoken correction. It joins the current run instead of
    /// cancelling it and starting a new session; when idle it starts a task.
    func steer(_ text: String) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        if question != nil { answer(clean); return }
        guard isRunning else { run(prompt: clean); return }
        steeringQueue.append(clean)
        Task { await self.say("steer: \(clean)", as: .user, text: clean) }
    }

    /// Called by the nonisolated loop on the main actor.
    func takeSteering() -> [String] {
        let pending = steeringQueue
        steeringQueue.removeAll()
        return pending
    }

    func clearConversation() {
        conversation = []
        UserDefaults.standard.removeObject(forKey: Self.conversationTimestampKey)
        try? FileManager.default.removeItem(at: Self.conversationURL)
    }

    private func recordConversation(prompt: String, outcome: String) {
        let reply: String
        if outcome.hasPrefix("done: ") { reply = String(outcome.dropFirst(6)) }
        else if outcome == "stopped" { return }
        else if outcome.hasPrefix("error: ") { reply = "Could not complete: \(outcome.dropFirst(7))" }
        else { reply = outcome }
        guard !reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        conversation.append(["role": "user", "content": prompt])
        conversation.append(["role": "assistant", "content": reply])
        if conversation.count > Self.conversationLimit {
            conversation = Array(conversation.suffix(Self.conversationLimit))
        }
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.conversationTimestampKey)
        try? JSONEncoder().encode(conversation).write(to: Self.conversationURL, options: .atomic)
    }

    private func waitForAnswer(_ text: String) async -> String {
        await withCheckedContinuation { waiter in
            if Task.isCancelled { return waiter.resume(returning: "") }
            question = text
            answerWaiter = waiter
        }
    }

    func deleteRun(_ id: UUID) {
        guard id != liveRun?.id else { return }
        removeShots(history.filter { $0.id == id })
        history.removeAll { $0.id == id }
        try? JSONEncoder().encode(history).write(to: Self.historyURL, options: .atomic)
    }

    func clearHistory() {
        removeShots(history)
        history = []
        try? FileManager.default.removeItem(at: Self.historyURL)
    }

    private func saveLiveRun(outcome: String? = nil) {
        guard var run = liveRun else { return }
        if let outcome { run.outcome = outcome }
        run.log = log
        run.entries = entries
        liveRun = run
        if let i = history.firstIndex(where: { $0.id == run.id }) {
            history[i] = run
        } else {
            history.insert(run, at: 0)
            removeShots(Array(history.dropFirst(Self.historyLimit)))
            history = Array(history.prefix(Self.historyLimit))
        }
        try? JSONEncoder().encode(history).write(to: Self.historyURL, options: .atomic)
    }

    private func removeShots(_ runs: [RunRecord]) {
        for entry in runs.flatMap({ $0.entries ?? [] }) where entry.shot == true {
            try? FileManager.default.removeItem(at: entry.shotURL)
        }
    }

    // Silent audio / low-accuracy location keep us alive while other apps are in front.
    private func startKeepAlive() {
        BackgroundAudioManager.shared.requestStart()
        BackgroundLocationManager.shared.requestStart()
    }

    private func stopKeepAlive() {
        BackgroundAudioManager.shared.requestStop()
        BackgroundLocationManager.shared.requestStop()
    }

    // Lock Screen / Dynamic Island mirror of the log. iOS only lets an app create a
    // Live Activity while it is in the foreground, so HandsFree opens one when Talk
    // is tapped; tasks started later (even after an early app launch) reuse it.
    private func requestActivityIfNeeded(prompt: String, running: Bool = true,
                                         listening: Bool = false, line: String = "Working") -> Bool {
        if let activity, activity.activityState == .active || activity.activityState == .stale {
            activityState.prompt = prompt
            return true
        }
        for old in Activity<AgentActivityAttributes>.activities {
            Task { await old.end(nil, dismissalPolicy: .immediate) }
        }
        var state = AgentActivityAttributes.ContentState(step: 0, line: line, running: running,
                                                         prompt: prompt, listening: listening)
        do {
            let requested = try Activity.request(
                attributes: AgentActivityAttributes(prompt: prompt, startedAt: .now),
                content: ActivityContent(state: state, staleDate: nil)
            )
            activity = requested
            activityState = state
            Connection.debugLog("activity: requested \(requested.id)")
            return true
        } catch {
            appLog.error("Live Activity failed to start: \(error.localizedDescription, privacy: .public)")
            Connection.debugLog("activity: request failed: \(error.localizedDescription)")
            activityState = state
            return false
        }
    }

    private func ensureActivity(prompt: String) {
        let listening = HandsFree.shared.isOn
        if let activity, activity.activityState == .active || activity.activityState == .stale {
            activityState.prompt = prompt
            activityState.running = true
            activityState.listening = listening
            activityState.step = 0
            activityState.line = "Working"
            pushActivityState()
            return
        }
        guard requestActivityIfNeeded(prompt: prompt) else { return }
        activityState.running = true
        activityState.listening = listening
        activityState.step = 0
        activityState.line = "Working"
        pushActivityState()
    }

    private func pushActivityState() {
        guard let activity else { return }
        let content = ActivityContent(state: activityState, staleDate: nil)
        Task { await activity.update(content) }
    }

    private func updateActivity(line: String, step: Int?, alert: String? = nil) {
        guard let activity else { return }
        activityState.line = line
        if let step { activityState.step = step }
        let content = ActivityContent(state: activityState, staleDate: nil)
        let alertConfig = alert.map {
            AlertConfiguration(title: "iPhone Use",
                               body: LocalizedStringResource(stringLiteral: String($0.prefix(160))),
                               sound: .default)
        }
        Task { await activity.update(content, alertConfiguration: alertConfig) }
    }

    /// Called by HandsFree.start() while the app is foreground. Keeps one Live
    /// Activity alive for the whole hands-free session, showing the current line.
    func beginListeningActivity() {
        if activity == nil || !(activity?.activityState == .active || activity?.activityState == .stale) {
            guard requestActivityIfNeeded(prompt: "Hands-free", running: false,
                                          listening: true, line: "Listening") else { return }
        }
        activityState.prompt = "Hands-free"
        activityState.running = false
        activityState.listening = true
        activityState.step = 0
        activityState.line = "Listening"
        pushActivityState()
    }

    func endListeningActivity() {
        guard let activity else { return }
        activityState.running = false
        activityState.listening = false
        activityState.line = "Stopped"
        let content = ActivityContent(state: activityState, staleDate: nil)
        self.activity = nil
        Connection.debugLog("activity: ended")
        Task { await activity.end(content, dismissalPolicy: .immediate) }
    }

    private func finishActivity(outcome: String) {
        guard let activity else { return }
        activityState.running = false
        activityState.step = 0
        activityState.line = Self.uiLine(outcome)
        let stillListening = HandsFree.shared.isOn
        activityState.listening = stillListening
        let content = ActivityContent(state: activityState, staleDate: nil)
        if stillListening {
            Task { await activity.update(content) }
        } else {
            self.activity = nil
            Connection.debugLog("activity: ended")
            Task { await activity.end(content, dismissalPolicy: .after(.now.addingTimeInterval(12))) }
        }
    }

    /// Test hook, no LLM: "open com.apple.Preferences; wait 2; tap 0.26 0.2; shot a".
    /// Coordinates are 0...1; shots land in Documents.
    func runScript(_ script: String) {
        isRunning = true
        startKeepAlive()
        task = Task.detached { [weak self] in
            await Connection.shared.connect()
            let device = DeviceSession.shared
            for line in script.split(separator: ";").map({ $0.split(separator: " ").map(String.init) }) where !line.isEmpty {
                let n = line.dropFirst().compactMap { Double($0) }.map { CGFloat($0) }
                let t0 = Date()
                do {
                    switch line[0] {
                    case "open": try device.agentLaunch(bundleID: line[1])
                    case "tap": try device.agentTouch(from: CGPoint(x: n[0], y: n[1]), to: CGPoint(x: n[0], y: n[1]))
                    case "swipe": try device.agentTouch(from: CGPoint(x: n[0], y: n[1]), to: CGPoint(x: n[2], y: n[3]))
                    case "press": try device.agentTouch(from: CGPoint(x: n[0], y: n[1]), to: CGPoint(x: n[0], y: n[1]), holdMs: 800)
                    case "type": try device.agentType(line.dropFirst().joined(separator: " "))
                    case "clear": try device.agentClearText()
                    case "paste":
                        let txt = line.dropFirst().joined(separator: " ")
                        await MainActor.run { UIPasteboard.general.string = txt }
                        try? await Task.sleep(for: .milliseconds(40))
                        try device.agentKeyCombo(modifier: 0xE3, key: 0x19)
                    case "home": try device.agentHome()
                    case "wait": try? await Task.sleep(for: .seconds(n[0]))
                    case "shot":
                        let image = try device.agentScreenshot()
                        try image.write(to: URL.documentsDirectory.appending(path: "\(line[1]).\(image.first == 0xFF ? "jpg" : "png")"))
                    case "live": try LiveScreen.shared.start(device)
                    case "unlive": await self?.say(LiveScreen.shared.stop())
                    default: break
                    }
                    await self?.say(String(format: "ok: %@ (%.0f ms)", line.joined(separator: " "), Date().timeIntervalSince(t0) * 1000))
                } catch {
                    await self?.say("failed: \(line.joined(separator: " ")): \(error.localizedDescription)")
                }
            }
            await self?.say("script done")
            await self?.finishScript()
        }
    }

    #if DEBUG
    /// `-demoChat YES`: a fake run with placeholder screenshots and a question, to check the
    /// chat layout on the simulator (no device, no LLM).
    func runDemo() {
        isRunning = true
        entries = [ChatEntry(kind: .user, text: "Order my usual coffee from Starbucks")]
        let steps = [
            ("open_app name=Starbucks", "Opening Starbucks directly."),
            ("tap x=225 y=880", "The Order tab is at the bottom."),
            ("swipe x1=225 x2=225 y1=700 y2=300", "Scrolling to find recent orders."),
            ("tap x=120 y=410", "Two recent orders match, I need to know which one."),
            ("tap x=225 y=620", "Adding the chosen drink to the bag."),
            ("tap x=380 y=900", "Checking out."),
        ]
        task = Task {
            for (i, step) in steps.enumerated() {
                try? await Task.sleep(for: .seconds(1.2))
                if Task.isCancelled { break }
                await say(step.0, step: i + 1, text: "\(i + 1). \(step.0)", thought: step.1, image: Self.demoShot(i))
                if i == 3 {
                    let question = "Your recent orders: Oat Latte (Grande) or Cold Brew (Venti). Which one?"
                    await say("question", as: .assistant, text: question)
                    let answer = await waitForAnswer(question)
                    if Task.isCancelled { break }
                    await say("answer", as: .user, text: answer)
                }
            }
            if !Task.isCancelled { await say("done", as: .assistant, text: "Ordered, pickup in 8 minutes.") }
            isRunning = false
        }
    }

    private static func demoShot(_ i: Int) -> Data? {
        let size = CGSize(width: 450, height: 975)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            UIColor(hue: CGFloat(i) * 0.13, saturation: 0.35, brightness: 0.9, alpha: 1).setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            ("\(i + 1)" as NSString).draw(at: CGPoint(x: 160, y: 380), withAttributes: [.font: UIFont.boldSystemFont(ofSize: 160)])
        }.jpegData(compressionQuality: 0.7)
    }
    #endif

    private func finishScript() {
        stopKeepAlive()
        isRunning = false
    }

    /// Appends to the chat (as `text`, defaulting to `line`), the log and the Live Activity.
    /// A step can carry its reasoning and its screenshot (JPEG), shown together in the carousel.
    nonisolated private func say(_ line: String, step: Int? = nil, as kind: ChatEntry.Kind = .step, text: String? = nil,
                                 thought: String? = nil, image: Data? = nil, touches: [CGPoint]? = nil) async {
        let time = Date().formatted(date: .omitted, time: .standard)
        let stamped = (thought.map { "\(time) · \($0)\n" } ?? "") + "\(time) \(line)\n"
        var entry = ChatEntry(kind: kind, text: text ?? line, thought: thought)
        entry.touches = touches
        if let image {
            try? FileManager.default.createDirectory(at: ChatEntry.shotsURL, withIntermediateDirectories: true)
            entry.shot = (try? image.write(to: entry.shotURL)) != nil
        }
        await MainActor.run { [entry] in
            self.log += stamped
            self.entries.append(entry)
            let display = thought ?? Self.uiLine(line)
            let alertText: String?
            if line.hasPrefix("question: ") {
                alertText = "Question: \(line.dropFirst(10))"
            } else if line.hasPrefix("confirm: ") {
                alertText = "Confirm: \(line.dropFirst(9))"
            } else if display.hasPrefix("Done: ") {
                alertText = display
            } else {
                alertText = nil
            }
            self.updateActivity(line: display, step: step, alert: alertText)
            self.saveLiveRun()
        }
        if let handle = try? FileHandle(forWritingTo: Self.logURL) {
            handle.seekToEndOfFile()
            handle.write(Data(stamped.utf8))
            try? handle.close()
        } else {
            try? Data(stamped.utf8).write(to: Self.logURL)
        }
    }

    /// Returns the outcome line for the history.
    nonisolated private func loop(prompt: String, config: LLMConfig, previous: [[String: String]]) async -> String {
        let device = DeviceSession.shared
        await say("task: \(prompt)", as: .user, text: prompt)

        var apps: [String: String]
        do {
            apps = try device.getAllApps()
        } catch {
            await Connection.shared.recoverAfterTunnelLoss()
            do {
                apps = try device.getAllApps()
            } catch {
                return "error: no tunnel: \(error.localizedDescription)"
            }
        }
        var messages = Decide.firstMessages(task: prompt, config: config, previous: previous)
        if !Self.liveScreenUnsupported {
            do {
                try LiveScreen.shared.start(device)
            } catch {
                if error.localizedDescription.contains("27.0") || error.localizedDescription.contains("9021") {
                    Self.liveScreenUnsupported = true
                }
                // Internal detail; keep it out of the visible transcript/caption.
                appLog.notice("Live screen unavailable; using screenshots: \(error.localizedDescription, privacy: .public)")
            }
        }
        defer { if !Self.liveScreenUnsupported { LiveScreen.shared.stop() } }

        for step in 1...config.maxSteps {
            if Task.isCancelled { return "stopped" }
            if Spend.exceeded { return "error: \(Spend.reachedMessage)" }
            let steers = await MainActor.run { PhoneAgent.shared.takeSteering() }
            for steer in steers {
                messages.append(["role": "user", "content": "Owner steering message while you work: \(steer). Apply it from the next screenshot and adapt now; do not restart the task."])
            }
            let t0 = Date()
            var raw: Data
            do {
                raw = try device.agentScreenshot()
            } catch {
                await say("Reconnecting…")
                await Connection.shared.recoverAfterTunnelLoss()
                do {
                    raw = try device.agentScreenshot()
                } catch {
                    return "error: screenshot failed: \(error.localizedDescription)"
                }
            }
            if Self.isMostlyBlack(raw) {
                try? await Task.sleep(for: .milliseconds(700))
                raw = (try? device.agentScreenshot()) ?? raw
            }
            let tShot = Date().timeIntervalSince(t0)

            let decision: Decide.Decision
            let spentBefore = Decide.spent
            defer { Spend.add(Decide.spent - spentBefore) }
            do {
                decision = try await Decide.next(task: prompt, messages: &messages, screenshot: raw, step: step,
                                                 config: config)
            } catch {
                if Task.isCancelled { return "stopped" }
                return "error: LLM: \(error.localizedDescription)"
            }
            let (reply, image, timing) = (decision.reply, decision.image, decision.timing)

            let calls = (reply["tool_calls"] as? [[String: Any]]) ?? []
            guard !calls.isEmpty else {
                let text = (reply["content"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    // Models sometimes answer in plain text instead of calling done;
                    // finish immediately instead of burning another model round-trip.
                    // Return without calling say(...) here because run() logs the outcome.
                    return "done: \(text)"
                }
                await say("model replied without an action")
                messages.append(["role": "user", "content": "Call a tool."])
                continue
            }

            let thought = (reply["content"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            for (idx, call) in calls.enumerated() {
                guard let function = call["function"] as? [String: Any],
                      let name = function["name"] as? String,
                      let callID = call["id"] as? String else {
                    if let callID = call["id"] as? String {
                        messages.append(["role": "tool", "tool_call_id": callID, "content": "error: malformed tool call"])
                    }
                    continue
                }
                let args = (function["arguments"] as? String)
                    .flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] } ?? [:]
                let keys = ["tap": ["x", "y"], "double_tap": ["x", "y"], "long_press": ["x", "y"], "swipe": ["x1", "y1", "x2", "y2"]][name] ?? []
                let touches = stride(from: 0, to: keys.count, by: 2).map {
                    CGPoint(x: Self.num(args[keys[$0]]) / image.size.width, y: Self.num(args[keys[$0 + 1]]) / image.size.height)
                }
                await say(String(format: "%d %@ %@  (shot %.1fs, %@)", step, name, Self.compact(args), tShot, timing), step: step,
                          text: "\(step). \(name) \(Self.compact(args))",
                          thought: idx == 0 ? thought : nil,
                          image: idx == 0 ? image.data : nil,
                          touches: touches.isEmpty ? nil : touches)

                if name == "done" {
                    // Like Skydive, stay in whatever app the task ended in; the spoken
                    // summary (hands-free) or the Live Activity reports completion.
                    // Models sometimes put the answer in their message and leave the summary empty.
                    let summary = (args["summary"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? thought ?? ""
                    return "done: \(summary)"
                }
                if name == "ask_user_question" {
                    let question = args["question"] as? String ?? ""
                    let handsFreeOn = await MainActor.run { HandsFree.shared.isOn }
                    if !handsFreeOn {
                        try? device.agentLaunch(bundleID: Bundle.main.bundleIdentifier ?? "")
                    }
                    await say("question: \(question)", step: step, as: .assistant, text: question)
                    let answer = await waitForAnswer(question)
                    if Task.isCancelled { return "stopped" }
                    await say("answer: \(answer)", as: .user, text: answer)
                    messages.append(["role": "tool", "tool_call_id": callID, "content": "The user answered: \(answer)"])
                    for trailing in calls.dropFirst(idx + 1) {
                        if let tid = trailing["id"] as? String {
                            messages.append(["role": "tool", "tool_call_id": tid, "content": "skipped"])
                        }
                    }
                    break
                }
                if name == "tap" || name == "long_press" || name == "double_tap" {
                    let point = CGPoint(x: Self.num(args["x"]), y: Self.num(args["y"]))
                    if let label = await Self.riskyLabel(at: point, imageSize: image.size, screenshot: image.data) {
                        let confirmPrompt = "Allow tapping “\(label)”?"
                        await say("confirm: \(confirmPrompt)", step: step)
                        let allowed = await askForConfirmation(confirmPrompt)
                        if !allowed {
                            await say("declined: \(label)")
                            return "stopped"
                        }
                    }
                }
                let result: String
                var failed = false
                do {
                    try await Self.perform(name, args, imageSize: image.size, screenshot: image.data, apps: apps, device: device)
                    result = "ok"
                } catch {
                    if Task.isCancelled || error is CancellationError { return "stopped" }
                    failed = true
                    result = "error: \(error.localizedDescription)"
                    await say(result)
                }
                messages.append(["role": "tool", "tool_call_id": callID, "content": result])
                if failed {
                    for trailing in calls.dropFirst(idx + 1) {
                        if let tid = trailing["id"] as? String {
                            messages.append(["role": "tool", "tool_call_id": tid, "content": "skipped: previous action failed"])
                        }
                    }
                    break
                }
                let isLast = (idx == calls.count - 1)
                let delayMs: Int
                if isLast {
                    delayMs = name == "open_app" ? 1200 : (name == "wait" ? 50 : 250)
                } else {
                    delayMs = name == "open_app" ? 1200 : (name == "tap" ? 450 : 250)
                }
                try? await Task.sleep(for: .milliseconds(delayMs))
            }
        }
        return "gave up after \(config.maxSteps) steps"
    }

    nonisolated private static func perform(_ name: String, _ args: [String: Any], imageSize: CGSize, screenshot: Data,
                                             apps: [String: String], device: DeviceSession) async throws {
        func point(_ x: String, _ y: String) -> CGPoint {
            CGPoint(x: num(args[x]) / imageSize.width, y: num(args[y]) / imageSize.height)
        }
        switch name {
        case "tap":
            let p = point("x", "y")
            try device.agentTouch(from: p, to: p)
        case "double_tap":
            let p = point("x", "y")
            try device.agentTouch(from: p, to: p)
            try? await Task.sleep(for: .milliseconds(90))
            try device.agentTouch(from: p, to: p)
        case "long_press":
            let p = point("x", "y")
            try device.agentTouch(from: p, to: p, holdMs: 800)
        case "scroll":
            try device.agentScroll(direction: args["direction"] as? String ?? "down",
                                   amount: args["amount"] as? String ?? "medium")
        case "swipe":
            try device.agentTouch(from: point("x1", "y1"), to: point("x2", "y2"))
        case "back":
            try device.agentBack()
        case "type":
            let text = args["text"] as? String ?? ""
            let replace = (args["replace"] as? Bool) ?? ((args["replace"] as? NSNumber)?.boolValue ?? false)
            let submit = (args["submit"] as? Bool) ?? ((args["submit"] as? NSNumber)?.boolValue ?? false)
            try await typeSmart(text, replace: replace, submit: submit, screenshot: screenshot, device: device)
        case "clear_text":
            let t0 = Date()
            try device.agentClearText()
            Connection.debugLog(String(format: "clear_text: %.0f ms", Date().timeIntervalSince(t0) * 1000))
        case "wait":
            let raw = Double(num(args["seconds"]))
            let clamped = min(5.0, max(0.5, raw > 0 ? raw : 1.5))
            try await Task.sleep(for: .milliseconds(Int(clamped * 1000)))
            return
        case "volume":
            let dir = (args["direction"] as? String ?? "up").lowercased()
            let code: UInt64 = (dir == "down") ? 0xEA : 0xE9
            try device.agentButton(page: 0x0C, code: code, holdMs: 80)
        case "home":
            try device.agentHome()
        case "open_app":
            let appName = args["name"] as? String ?? args["bundle_id"] as? String ?? ""
            guard let bundleID = Decide.appBundleID(appName, in: apps) else {
                let similar = Decide.similarApps(appName, in: apps)
                throw NSError(domain: "agent", code: 3, userInfo: [NSLocalizedDescriptionKey: "No app named \"\(appName)\""
                    + (similar.isEmpty ? "." : ". Similar: " + similar.joined(separator: ", "))])
            }
            try device.agentLaunch(bundleID: bundleID)
        default:
            throw NSError(domain: "agent", code: 1, userInfo: [NSLocalizedDescriptionKey: "unknown tool \(name)"])
        }
        // ponytail: 1519 is the undocumented "peek" tap; UIFeedbackGenerator is silent while
        // another app is in front, which is where the agent acts.
        AudioServicesPlaySystemSound(1519)
    }

    // MARK: - Smart ASCII + Arabic keyboard typing

    nonisolated private static let arabicKeyMap: [Character: CGPoint] = {
        var map: [Character: CGPoint] = [:]
        // Measured from WDA element tree on iPhone 15 (393x852, iOS 26.7.3).
        let rows: [(y: CGFloat, keys: [Character])] = [
            (0.6984, ["ض", "ص", "ث", "ق", "ف", "غ", "ع", "ه", "خ", "ح", "ج"]),
            (0.7617, ["ش", "س", "ي", "ب", "ل", "ا", "ت", "ن", "م", "ك", "ة"]),
            (0.8251, ["ء", "ظ", "ط", "ذ", "د", "ز", "ر", "و", "ى"]),
        ]
        for row in rows {
            for (col, ch) in row.keys.enumerated() {
                map[ch] = CGPoint(x: 0.0558 + CGFloat(col) * 0.0893, y: row.y)
            }
        }
        return map
    }()

    nonisolated private static func containsArabicText(_ text: String) -> Bool {
        text.unicodeScalars.contains {
            (0x0600...0x06FF).contains($0.value) || (0x0750...0x077F).contains($0.value)
                || (0x08A0...0x08FF).contains($0.value) || (0xFB50...0xFDFF).contains($0.value)
                || (0xFE70...0xFEFF).contains($0.value)
        }
    }

    private enum KeyboardKind { case arabic, english, unknown }

    nonisolated private static func detectKeyboard(in data: Data) -> KeyboardKind {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let fullImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return .unknown }
        let h = fullImage.height
        let w = fullImage.width
        let kbRect = CGRect(x: 0, y: CGFloat(h) * 0.65, width: CGFloat(w), height: CGFloat(h) * 0.28).integral
        guard kbRect.width >= 16, kbRect.height >= 16, let kb = fullImage.cropping(to: kbRect) else { return .unknown }

        func recognize(languages: [String]) -> [String] {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = false
            request.recognitionLanguages = languages
            let handler = VNImageRequestHandler(cgImage: kb, options: [:])
            try? handler.perform([request])
            return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
        }

        let enTexts = recognize(languages: ["en-US"])
        let enJoined = enTexts.joined(separator: " ")
        var latinKeys = 0
        for token in enJoined.split(whereSeparator: { $0.isWhitespace }) {
            let upper = token.uppercased()
            if upper.count == 1, let c = upper.first, ("A"..."Z").contains(c) {
                latinKeys += 1
            } else if upper == "SPACE" || upper == "RETURN" {
                latinKeys += 2
            }
        }

        let arTexts = recognize(languages: ["ar-SA"])
        let arJoined = arTexts.joined(separator: " ")
        let arabicCount = arJoined.unicodeScalars.filter { (0x0621...0x064A).contains($0.value) }.count
        let hasArabicDigits = arJoined.contains("١٢٣") || arJoined.contains("أعداد")

        let result: KeyboardKind
        if hasArabicDigits || arabicCount >= 3 {
            result = .arabic
        } else if latinKeys >= 3 {
            result = .english
        } else if arabicCount >= 1 {
            result = .arabic
        } else {
            result = .unknown
        }
        Connection.debugLog("kb: \(result) ar=\(arabicCount) lat=\(latinKeys) en=[\(enJoined.prefix(40))] arTxt=[\(arJoined.prefix(40))]")
        return result
    }

    nonisolated private static func normalizeForArabicKeyboard(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            let v = scalar.value
            // Strip tashkeel / tatweel
            if (0x064B...0x065F).contains(v) || v == 0x0670 || v == 0x0640 { continue }
            switch scalar {
            case "أ", "إ", "آ": out.append("ا")
            case "ؤ": out.append("و")
            case "ئ": out.append("ي")
            case "٠": out.append("0")
            case "١": out.append("1")
            case "٢": out.append("2")
            case "٣": out.append("3")
            case "٤": out.append("4")
            case "٥": out.append("5")
            case "٦": out.append("6")
            case "٧": out.append("7")
            case "٨": out.append("8")
            case "٩": out.append("9")
            default: out.append(scalar)
            }
        }
        return String(out)
    }

    nonisolated private static func hasNonASCII(_ text: String) -> Bool {
        text.unicodeScalars.contains { !$0.isASCII }
    }

    nonisolated private static func findAllowPasteDismiss(in data: Data) -> (found: Bool, dismissPoint: CGPoint?) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return (false, nil) }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.recognitionLanguages = ["en-US", "ar-SA"]
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        try? handler.perform([request])
        var sawPrompt = false
        var dismiss: CGPoint?
        for obs in request.results ?? [] {
            guard let text = obs.topCandidates(1).first?.string else { continue }
            let lower = text.lowercased()
            if lower.contains("don't allow paste") || lower.contains("dont allow paste") || text.contains("عدم السماح باللصق") || text.contains("عدم السماح") {
                sawPrompt = true
                let box = obs.boundingBox
                dismiss = CGPoint(x: box.midX, y: 1.0 - box.midY)
            } else if lower.contains("allow paste") || lower.contains("would like to paste") || text.contains("السماح باللصق") {
                sawPrompt = true
            }
        }
        return (sawPrompt, dismiss)
    }

    nonisolated private static func textAreaDiffRatio(before: Data, after: Data) -> Double {
        func sample(_ data: Data) -> [UInt8]? {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let full = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
            let w = full.width, h = full.height
            let rect = CGRect(x: 0, y: CGFloat(h) * 0.08, width: CGFloat(w), height: CGFloat(h) * 0.56).integral
            guard rect.width >= 16, rect.height >= 16, let crop = full.cropping(to: rect) else { return nil }
            let sw = 48, sh = 64
            var pixels = [UInt8](repeating: 0, count: sw * sh * 4)
            guard let ctx = CGContext(data: &pixels, width: sw, height: sh, bitsPerComponent: 8, bytesPerRow: sw * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            ctx.interpolationQuality = .low
            ctx.draw(crop, in: CGRect(x: 0, y: 0, width: sw, height: sh))
            return pixels
        }
        guard let p1 = sample(before), let p2 = sample(after), p1.count == p2.count else { return 0 }
        let total = p1.count / 4
        var changed = 0
        for i in stride(from: 0, to: p1.count, by: 4) {
            let delta = abs(Int(p1[i]) - Int(p2[i]))
                + abs(Int(p1[i + 1]) - Int(p2[i + 1]))
                + abs(Int(p1[i + 2]) - Int(p2[i + 2]))
            if delta > 24 { changed += 1 }
        }
        return Double(changed) / Double(max(1, total))
    }

    nonisolated private static func tryInstantPaste(_ text: String, submit: Bool, beforeShot: Data,
                                                    device: DeviceSession) async throws -> Bool {
        await MainActor.run { UIPasteboard.general.string = text }
        try await Task.sleep(for: .milliseconds(40))
        try device.agentKeyCombo(modifier: 0xE3, key: 0x19) // Cmd+V
        if Self.pasteVerified == nil {
            try await Task.sleep(for: .milliseconds(250))
            let afterShot = try device.agentScreenshot()
            let prompt = findAllowPasteDismiss(in: afterShot)
            if prompt.found {
                Self.pasteVerified = false
                if let pt = prompt.dismissPoint {
                    try? device.agentTouch(from: pt, to: pt)
                    try? await Task.sleep(for: .milliseconds(250))
                }
                Connection.debugLog("paste: blocked by Allow Paste prompt -> fallback to batch")
                return false
            }
            let diff = textAreaDiffRatio(before: beforeShot, after: afterShot)
            if diff < 0.002 {
                Self.pasteVerified = false
                Connection.debugLog(String(format: "paste: no visual change (diff=%.4f) -> fallback to batch", diff))
                return false
            }
            Self.pasteVerified = true
            Connection.debugLog(String(format: "paste: verified instant! (diff=%.4f)", diff))
        }
        if submit {
            try device.agentKeyCombo(modifier: 0, key: 0x28) // Return
        }
        return true
    }

    nonisolated private static func typeSmart(_ text: String, replace: Bool, submit: Bool, screenshot: Data,
                                              device: DeviceSession) async throws {
        let t0 = Date()
        var beforeShot = screenshot
        if replace {
            try device.agentClearText()
            try await Task.sleep(for: .milliseconds(100))
            if Self.pasteVerified == nil, let postClear = try? device.agentScreenshot() {
                beforeShot = postClear
            }
        }
        // Try instant Cmd+V paste for non-ASCII (Arabic/emoji) or longer strings.
        if (hasNonASCII(text) || text.count >= 10), Self.pasteVerified != false {
            if try await tryInstantPaste(text, submit: submit, beforeShot: beforeShot, device: device) {
                Connection.debugLog(String(format: "type: mode=paste len=%d replace=%d submit=%d %.0f ms",
                                           text.count, replace ? 1 : 0, submit ? 1 : 0, Date().timeIntervalSince(t0) * 1000))
                return
            }
        }
        let finalText = (submit && !text.hasSuffix("\n")) ? (text + "\n") : text
        guard containsArabicText(finalText) else {
            try device.agentType(finalText)
            Connection.debugLog(String(format: "type: mode=hid_ascii len=%d replace=%d submit=%d %.0f ms",
                                       finalText.count, replace ? 1 : 0, submit ? 1 : 0, Date().timeIntervalSince(t0) * 1000))
            return
        }
        let normalized = normalizeForArabicKeyboard(finalText)
        var currentShot = beforeShot
        var kind = detectKeyboard(in: currentShot)
        if kind != .arabic, let fresh = try? device.agentScreenshot() {
            currentShot = fresh
            kind = detectKeyboard(in: currentShot)
        }
        // Only tap Globe while English is positively confirmed (or once on unknown).
        // Never double-toggle blindly when OCR is uncertain, or Arabic flips back to English.
        let globe = CGPoint(x: 0.1069, y: 0.9601)
        if kind == .unknown {
            try Task.checkCancellation()
            try device.agentTouch(from: globe, to: globe)
            try await Task.sleep(for: .milliseconds(450))
            if let fresh = try? device.agentScreenshot() {
                currentShot = fresh
                kind = detectKeyboard(in: currentShot)
            }
        }
        for _ in 0..<3 where kind == .english {
            try Task.checkCancellation()
            try device.agentTouch(from: globe, to: globe)
            try await Task.sleep(for: .milliseconds(450))
            if let fresh = try? device.agentScreenshot() {
                currentShot = fresh
                kind = detectKeyboard(in: currentShot)
            } else {
                break
            }
        }
        let spacePt = CGPoint(x: 0.4402, y: 0.8885)
        let retPt = CGPoint(x: 0.8702, y: 0.8885)
        var points: [CGPoint] = []
        var asciiBuf = ""
        func flushPoints() throws {
            guard !points.isEmpty else { return }
            try Task.checkCancellation()
            try device.agentTapBatch(points, tapMs: 30, gapMs: 45)
            points.removeAll(keepingCapacity: true)
        }
        func flushASCII() throws {
            guard !asciiBuf.isEmpty else { return }
            try Task.checkCancellation()
            try device.agentType(asciiBuf)
            asciiBuf = ""
        }
        for ch in normalized {
            if ch == " " {
                try flushASCII()
                points.append(spacePt)
            } else if ch == "\n" {
                try flushASCII()
                points.append(retPt)
            } else if let pt = arabicKeyMap[ch] {
                try flushASCII()
                points.append(pt)
            } else if ch.isASCII {
                try flushPoints()
                asciiBuf.append(ch)
            }
        }
        try flushASCII()
        try flushPoints()
        Connection.debugLog(String(format: "type: mode=batch_ar len=%d replace=%d submit=%d %.0f ms",
                                   finalText.count, replace ? 1 : 0, submit ? 1 : 0, Date().timeIntervalSince(t0) * 1000))
    }

    nonisolated private static func num(_ value: Any?) -> CGFloat {
        if let n = value as? NSNumber { return CGFloat(n.doubleValue) }
        if let s = value as? String, let d = Double(s) { return CGFloat(d) }
        return 0
    }

    /// Compact, human-readable text for the Dynamic Island / Live Activity.
    nonisolated private static func uiLine(_ raw: String) -> String {
        if raw.hasPrefix("done: ") { return "Done: \(raw.dropFirst(6))" }
        if raw.hasPrefix("error: ") { return "Error: \(raw.dropFirst(7))" }
        if raw.hasPrefix("question: ") { return "Question: \(raw.dropFirst(10))" }
        if raw.hasPrefix("confirm: ") { return "Confirm: \(raw.dropFirst(9))" }
        if raw.hasPrefix("task: ") { return "Starting…" }
        var text = raw
        if let range = text.range(of: "  (shot ") { text = String(text[..<range.lowerBound]) }
        return text
    }

    // MARK: - Confirmation gate for sensitive controls

    /// Labels that commit an action the owner may not want to make silently.
    nonisolated(unsafe) private static let riskyWords = [
        "send", "post", "publish", "pay", "buy", "purchase", "order", "checkout", "check out",
        "delete", "remove", "erase", "uninstall", "log out", "sign out", "transfer", "subscribe",
        "confirm", "slide to", "place order", "reply", "call", "share", "allow", "grant",
        "إرسال", "ارسال", "نشر", "دفع", "شراء", "اشتر", "اطلب", "حذف", "مسح", "إزالة", "ازالة",
        "خروج", "تحويل", "تأكيد", "تاكيد", "اشتراك", "رد", "اتصال", "مشاركة", "سماح",
    ]

    /// Text under the point, if it looks like a send/pay/delete-style control.
    nonisolated private static func riskyLabel(at point: CGPoint, imageSize: CGSize,
                                               screenshot: Data) async -> String? {
        guard let source = CGImageSourceCreateWithData(screenshot as CFData, nil),
              let fullImage = CGImageSourceCreateImageAtIndex(source, 0, nil),
              imageSize.width > 0, imageSize.height > 0 else { return nil }
        let fullBounds = CGRect(x: 0, y: 0, width: fullImage.width, height: fullImage.height)
        let scaleX = CGFloat(fullImage.width) / imageSize.width
        let scaleY = CGFloat(fullImage.height) / imageSize.height
        let px = point.x * scaleX
        let py = point.y * scaleY
        let cropW = 180 * scaleX
        let cropH = 100 * scaleY
        let cropRect = CGRect(x: px - cropW / 2, y: py - cropH / 2, width: cropW, height: cropH)
            .intersection(fullBounds)
            .integral
        guard cropRect.width >= 8, cropRect.height >= 8,
              let image = fullImage.cropping(to: cropRect) else { return nil }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .fast
        request.usesLanguageCorrection = false
        request.recognitionLanguages = ["en-US", "ar-SA"]
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        try? handler.perform([request])
        let nx = (px - cropRect.minX) / cropRect.width
        let ny = 1 - (py - cropRect.minY) / cropRect.height
        for observation in request.results ?? [] {
            guard let text = observation.topCandidates(1).first?.string else { continue }
            let box = observation.boundingBox.insetBy(dx: -0.06, dy: -0.10)
            guard box.contains(CGPoint(x: nx, y: ny)) else { continue }
            let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
            // Body copy like "For your security, do not share this code" is not a button.
            guard clean.count <= 32 else { return nil }
            let folded = clean.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            let lower = folded.lowercased()
            guard !lower.contains("do not"), !lower.contains("don't"), !lower.contains("never"),
                  !lower.contains("undo send"), !lower.contains("unsend"),
                  !lower.contains("تراجع عن الإرسال"), !lower.contains("تراجع عن الارسال") else { return nil }
            let tokens = lower.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
            guard tokens.count <= 5 else { return nil }
            let hit = riskyWords.contains { word in
                let foldedWord = word.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current).lowercased()
                if foldedWord.contains(" ") { return lower.contains(foldedWord) }
                return tokens.contains(foldedWord)
            }
            return hit ? clean : nil
        }
        return nil
    }

    private static let denyWords = ["no", "nope", "cancel", "stop", "don't", "dont", "never", "go home", "home", "لا", "الغاء", "إلغاء", "توقف", "كلا", "الرئيسية"]
    private static let allowWords = ["yes", "yeah", "yep", "ok", "okay", "sure", "allow", "confirm", "do it", "go ahead", "نعم", "ايوه", "أيوه", "أكيد", "اكيد", "موافق"]

    /// Asks the owner (voice via HandsFree, or the answer field if the app is open)
    /// and returns true only on a clear yes. Does not open this app, so the target
    /// app stays in front and the approved tap still lands on the right screen.
    @MainActor
    private func askForConfirmation(_ question: String) async -> Bool {
        guard !Task.isCancelled else { return false }
        for _ in 0..<3 {
            let answer = (await waitForAnswer(question)).folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            let words = answer.lowercased()
            if Self.denyWords.contains(where: { words.contains($0) }) { return false }
            if Self.allowWords.contains(where: { words.contains($0) }) { return true }
        }
        return false
    }

    /// True when the middle vertical band (y=15%..85%) of the screenshot is >=97% pure black
    /// (typical of iOS cold-launch splash/transition frames where only the status bar is drawn).
    nonisolated private static func isMostlyBlack(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let fullImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return false }
        let h = fullImage.height
        let w = fullImage.width
        guard w >= 16, h >= 32 else { return false }
        let midRect = CGRect(x: 0, y: CGFloat(h) * 0.15, width: CGFloat(w), height: CGFloat(h) * 0.70).integral
        guard let mid = fullImage.cropping(to: midRect) else { return false }
        let sw = 32
        let sh = 48
        var pixels = [UInt8](repeating: 0, count: sw * sh * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: &pixels, width: sw, height: sh, bitsPerComponent: 8, bytesPerRow: sw * 4,
                                  space: colorSpace,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        ctx.interpolationQuality = .low
        ctx.draw(mid, in: CGRect(x: 0, y: 0, width: sw, height: sh))
        let total = sw * sh
        var blackCount = 0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            if pixels[i] < 12 && pixels[i + 1] < 12 && pixels[i + 2] < 12 {
                blackCount += 1
            }
        }
        return Double(blackCount) / Double(total) >= 0.97
    }

    nonisolated private static func compact(_ args: [String: Any]) -> String {
        args.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
    }
}
