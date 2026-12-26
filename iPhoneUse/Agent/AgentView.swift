//
//  AgentView.swift
//  iPhoneUse
//
//  ChatGPT-style layout, after github.com/PallavAg/Apple-Intelligence-Chat:
//  bubbles for the user, plain text for the agent, a floating glass composer,
//  and past runs in a chat list that slides in from the left.
//

import SwiftUI

struct AgentView: View {
    @ObservedObject private var agent = PhoneAgent.shared
    @ObservedObject private var connection = Connection.shared
    @ObservedObject private var llm = LLMSettings.shared
    @ObservedObject private var voice = VoiceRecorder.shared
    @ObservedObject private var handsFree = HandsFree.shared
    @State private var prompt = ""
    @FocusState private var composerFocused: Bool
    @State private var openRun: RunRecord.ID? // nil = the live chat
    @State private var menuOpen = false
    @State private var drag: CGFloat = 0
    @State private var showSettings = false
    @State private var showComposerOnHome = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var ink: Color { Color(red: 0.09, green: 0.16, blue: 0.26) }
    private var actionBlue: Color { Color(red: 0.14, green: 0.35, blue: 0.88) }
    private var skyTop: Color { Color(red: 0.88, green: 0.94, blue: 1.0) }
    private var skyBottom: Color { Color(red: 0.98, green: 0.99, blue: 1.0) }
    private var isSessionActive: Bool { handsFree.isOn || agent.isRunning }

    var body: some View {
        GeometryReader { geo in
            let menuWidth = min(geo.size.width * 0.8, 340)
            let offset = min(max((menuOpen ? menuWidth : 0) + drag, 0), menuWidth)
            ZStack(alignment: .leading) {
                ChatList(agent: agent, width: menuWidth, openRun: openRun, select: select,
                         reuse: { prompt = $0; select(nil) })
                    .accessibilityHidden(!menuOpen)
                // The mask reaches the screen edges, so the rounded corners follow the
                // display's instead of clipping the toolbar buttons.
                chat
                    .background(chatBackground)
                    .mask { RoundedRectangle(cornerRadius: offset > 0 ? 44 : 0, style: .continuous).ignoresSafeArea() }
                    .shadow(color: .black.opacity(offset > 0 ? 0.15 : 0), radius: 12)
                    .overlay {
                        if menuOpen { Color.black.opacity(0.001).onTapGesture { setMenu(false) } }
                    }
                    .offset(x: offset)
            }
            .gesture(DrawerPan(changed: { drag = $0 }) { x, velocity in
                // Project the fling so a quick flick opens or closes it, like ChatGPT's.
                let projected = x + velocity * 0.2
                let open = menuOpen ? projected > -80 : projected > 80
                withAnimation(.snappy) { menuOpen = open; drag = 0 }
                if open { composerFocused = false }
            })
            .sensoryFeedback(.impact(weight: .light), trigger: menuOpen)
            // Distinct from the chat's systemBackground so the panels separate in dark mode,
            // where the shadow is invisible.
            .background(Color(.secondarySystemBackground))
        }
        .onAppear { composerFocused = false }
        .sheet(isPresented: $showSettings) { SettingsView() }
        // iphoneuse://run?prompt=... starts a new session, like the Run Agent intent.
        .onOpenURL { url in
            if CellularShortcut.handle(url) { return }
            guard let linked = DeepLink.prompt(from: url), !agent.isRunning else { return }
            showSettings = false
            openRun = nil
            setMenu(false)
            agent.run(prompt: linked)
        }
        .task {
            #if DEBUG
            if UserDefaults.standard.bool(forKey: "demoChat") { return agent.runDemo() }
            #endif
            await connection.connect()
            // Test hooks: `devicectl device process launch ... -agentScript "..."` (no LLM, see
            // scripts/runscript.sh) or `-agentPrompt "..."` (real run).
            let launchArgs = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
            guard !agent.isRunning, agent.log.isEmpty else { return }
            if launchArgs["liveMicTest"] != nil { return LiveVoice.shared.micTest() }
            if let script = launchArgs["agentScript"] as? String {
                agent.runScript(script)
            } else if let auto = launchArgs["agentPrompt"] as? String, !auto.isEmpty {
                agent.run(prompt: auto)
            }
        }
    }

    @ViewBuilder
    private var chatBackground: some View {
        ZStack {
            LinearGradient(colors: [skyTop, skyBottom], startPoint: .top, endPoint: .bottom)
            if handsFree.isOn {
                LiveVoiceEdge(meter: handsFree.meter)
                    .ignoresSafeArea()
            }
        }
    }

    private var entries: [ChatEntry] {
        guard let openRun else { return agent.entries }
        guard let run = agent.history.first(where: { $0.id == openRun }) else { return [] }
        return run.entries ?? [ChatEntry(kind: .user, text: run.prompt), ChatEntry(kind: .assistant, text: run.log)]
    }

    /// Consecutive steps collapse into one carousel row.
    private var rows: [[ChatEntry]] {
        entries.reduce(into: []) { rows, entry in
            if entry.kind == .step, rows.last?.first?.kind == .step { rows[rows.count - 1].append(entry) } else { rows.append([entry]) }
        }
    }

    private var showsHome: Bool {
        openRun == nil && entries.isEmpty && !agent.isRunning
    }

    private var chat: some View {
        NavigationStack {
            ZStack(alignment: .top) {
                chatBackground.ignoresSafeArea()
                VStack(spacing: 0) {
                    header
                    if !isConnected {
                        ConnectionStatus(connection: connection, openSettings: { showSettings = true })
                            .padding(.horizontal, 16)
                            .frame(minHeight: 40)
                            .glass(in: Capsule())
                            .padding(.horizontal, 16)
                            .padding(.top, 4)
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }
                    if showsHome {
                        home
                    } else {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 12) {
                                ForEach(rows, id: \.first!.id) { row in
                                    if row[0].kind == .step { StepCarousel(steps: row) } else { ChatRow(entry: row[0]) }
                                }
                                if agent.isRunning && agent.question == nil && openRun == nil { PulsingDots() }
                            }
                            .padding()
                        }
                        .clipped()
                        .defaultScrollAnchor(.bottom)
                        .scrollDismissesKeyboard(.interactively)
                    }
                }
                .animation(.snappy, value: connection.step)
            }
            .safeAreaInset(edge: .bottom) {
                if showsHome {
                    homeBottomDock
                } else {
                    activeChatDock
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .navigationBar)
        }
    }

    private var homeBottomDock: some View {
        VStack(spacing: 10) {
            if showComposerOnHome {
                HStack(alignment: .bottom, spacing: 10) {
                    composerBody
                    Button {
                        withAnimation(.snappy) {
                            composerFocused = false
                            showComposerOnHome = false
                        }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(ink)
                            .frame(width: 48, height: 48)
                            .background(.white.opacity(0.88), in: Circle())
                            .overlay(Circle().strokeBorder(ink.opacity(0.08), lineWidth: 1))
                            .shadow(color: .black.opacity(0.06), radius: 8, y: 4)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Hide keyboard")
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            } else {
                HStack(spacing: 10) {
                    Button {
                        composerFocused = false
                        toggleSession()
                    } label: {
                        HStack(spacing: 10) {
                            if isSessionActive {
                                Image(systemName: "stop.fill").font(.headline)
                            } else if isConnected {
                                Image(systemName: "waveform").font(.title3.weight(.semibold))
                            }
                            Text(isSessionActive ? "Stop session" : (isConnected ? "Start session" : "Connecting…"))
                                .font(.headline)
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 20)
                        .frame(maxWidth: .infinity, minHeight: 58)
                        .background {
                            Capsule()
                                .fill(LinearGradient(
                                    colors: isSessionActive
                                        ? [Color(red: 0.85, green: 0.17, blue: 0.23), Color(red: 0.72, green: 0.08, blue: 0.17)]
                                        : [Color(red: 0.07, green: 0.42, blue: 0.92), actionBlue, Color(red: 0.18, green: 0.23, blue: 0.78)],
                                    startPoint: .topLeading, endPoint: .bottomTrailing
                                ))
                                .overlay(Capsule().strokeBorder(.white.opacity(0.24), lineWidth: 1))
                                .shadow(color: (isSessionActive ? Color.red : actionBlue).opacity(0.22), radius: 14, y: 7)
                        }
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.24), value: isSessionActive)

                    Button {
                        withAnimation(.snappy) {
                            showComposerOnHome = true
                            composerFocused = true
                        }
                    } label: {
                        Image(systemName: "keyboard")
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(ink)
                            .frame(width: 58, height: 58)
                            .background(.white.opacity(0.88), in: Circle())
                            .overlay(Circle().strokeBorder(ink.opacity(0.08), lineWidth: 1))
                            .shadow(color: .black.opacity(0.06), radius: 8, y: 4)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Type a message")
                }
                .padding(.horizontal, 20)
                Text(isSessionActive ? "On-device mic active · tap Stop anytime" : "Pause or stop anytime")
                    .font(.footnote)
                    .foregroundStyle(ink.opacity(0.62))
                    .padding(.bottom, 6)
            }
        }
        .padding(.top, 4)
        .onChange(of: agent.question) { _, question in
            if question != nil && !handsFree.isOn {
                openRun = nil; setMenu(false); showComposerOnHome = true; composerFocused = true
            }
        }
    }

    private var activeChatDock: some View {
        VStack(spacing: 8) {
            if let error = voice.error {
                Text(error).font(.footnote).foregroundStyle(.red).padding(.horizontal, 20)
            }
            if isSessionActive || handsFree.error != nil {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        LiveVoiceOrb(meter: handsFree.meter, live: handsFree.isOn)
                            .frame(width: 32, height: 32)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(activeDockStatus)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(handsFree.error != nil ? .red : ink)
                            if handsFree.isOn && !handsFree.transcript.isEmpty {
                                Text(handsFree.transcript)
                                    .font(.caption2)
                                    .foregroundStyle(ink.opacity(0.75))
                                    .lineLimit(2)
                            } else if handsFree.isOn && !handsFree.caption.isEmpty {
                                Text(handsFree.caption)
                                    .font(.caption2)
                                    .foregroundStyle(ink.opacity(0.60))
                                    .lineLimit(2)
                            }
                        }
                        Spacer(minLength: 4)
                        if handsFree.isOn {
                            Button { handsFree.cycleLocale() } label: {
                                Text(handsFree.localeBadge)
                                    .font(.caption2.weight(.semibold).monospaced())
                                    .foregroundStyle(ink)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 5)
                                    .background(Color(red: 0.90, green: 0.94, blue: 1.0), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Voice language \(handsFree.localeBadge)")
                        }
                        Button {
                            composerFocused = false
                            toggleSession()
                        } label: {
                            Label("Stop", systemImage: "stop.fill")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(
                                    Capsule().fill(LinearGradient(
                                        colors: [Color(red: 0.85, green: 0.17, blue: 0.23), Color(red: 0.72, green: 0.08, blue: 0.17)],
                                        startPoint: .topLeading, endPoint: .bottomTrailing
                                    ))
                                )
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Stop session")
                    }
                    composerRow
                        .padding(.horizontal, 6)
                        .padding(.vertical, 6)
                        .padding(.leading, 6)
                        .background(Color(red: 0.95, green: 0.97, blue: 1.0), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .onTapGesture { composerFocused = true }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(.white.opacity(0.92), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).strokeBorder(ink.opacity(0.08), lineWidth: 1))
                .shadow(color: .black.opacity(0.06), radius: 12, y: 4)
                .padding(.horizontal, 12)
                .padding(.bottom, 6)
            } else {
                composer
            }
        }
        .onChange(of: agent.question) { _, question in
            if question != nil {
                openRun = nil; setMenu(false)
                if !handsFree.isOn { composerFocused = true }
            }
        }
    }

    private var activeDockStatus: String {
        if let error = handsFree.error { return error }
        if agent.isRunning && agent.question != nil { return "Needs help" }
        if agent.isRunning { return "Working…" }
        if handsFree.isSpeaking { return "Speaking" }
        return "Listening"
    }

    private func toggleSession() {
        if agent.isRunning { agent.stop() }
        if handsFree.isOn {
            handsFree.stop()
        } else if !agent.isRunning {
            Task { await handsFree.start() }
        }
    }

    /// Clean Skydive top bar: icon-only history button, centered badge + title,
    /// compose (when in chat) and settings gear on the right.
    private var header: some View {
        HStack(spacing: 0) {
            Button { setMenu(true) } label: {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.title3)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("History")
            Spacer()
            HStack(spacing: 0) {
                if !showsHome {
                    Button { select(nil) } label: {
                        Image(systemName: "square.and.pencil")
                            .font(.title3)
                            .frame(width: 40, height: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("New Chat")
                }
                Button { showSettings = true } label: {
                    Image(systemName: "gearshape")
                        .font(.title3)
                        .overlay(alignment: .topTrailing) {
                            if needsSetup { BadgeDot().offset(x: 2, y: -2) }
                        }
                        .frame(width: 40, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(needsSetup ? "Settings, setup needed" : "Settings")
            }
        }
        .foregroundStyle(ink)
        .overlay {
            HStack(spacing: 8) {
                ZStack {
                    Circle()
                        .fill(LinearGradient(
                            colors: [Color(red: 0.07, green: 0.48, blue: 0.96), actionBlue],
                            startPoint: .topLeading, endPoint: .bottomTrailing
                        ))
                        .frame(width: 26, height: 26)
                        .shadow(color: actionBlue.opacity(0.28), radius: 5, y: 2)
                    Image(systemName: "waveform")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.white)
                }
                Text("iPhone Use")
                    .font(.title2.bold())
                    .foregroundStyle(ink)
            }
            .allowsHitTesting(false)
        }
        .padding(.horizontal, 10)
        .padding(.top, 4)
    }

    /// Skydive-clean home: breathing glass orb, crisp status, frosted language pill when live.
    private var home: some View {
        GeometryReader { geo in
            ScrollView {
                VStack(spacing: 0) {
                    Button {
                        composerFocused = false
                        Task { await handsFree.toggle() }
                    } label: {
                        AgentGlassBloom(size: 176,
                                        listening: handsFree.isOn && !agent.isRunning,
                                        visible: !showSettings && !menuOpen)
                            .scaleEffect(reduceMotion ? 1 : (handsFree.isOn && !agent.isRunning ? 1.055 : (agent.isRunning ? 0.96 : 1)))
                            .animation(reduceMotion ? nil : .spring(duration: 0.45, bounce: 0.19), value: handsFree.isOn)
                            .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: agent.isRunning)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(handsFree.isOn ? "Stop session" : "Start session")
                    .sensoryFeedback(.impact(weight: .medium), trigger: handsFree.isOn)

                    Text(homeTitle)
                        .font(.system(size: 30, weight: .bold))
                        .tracking(-0.9)
                        .foregroundStyle(ink)
                        .padding(.top, 26)
                        .contentTransition(.opacity)
                        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: homeTitle)

                    Text(homeSubtitle)
                        .font(.body)
                        .lineSpacing(3)
                        .foregroundStyle(ink.opacity(0.73))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 320)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 10)
                        .contentTransition(.opacity)
                        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: homeSubtitle)

                    if handsFree.isOn && !handsFree.transcript.isEmpty {
                        Text(handsFree.transcript)
                            .font(.subheadline)
                            .foregroundStyle(ink.opacity(0.85))
                            .multilineTextAlignment(.center)
                            .lineLimit(3)
                            .padding(.top, 10)
                            .padding(.horizontal, 24)
                    }

                    if handsFree.isOn {
                        Button { handsFree.cycleLocale() } label: {
                            Label(handsFree.localeBadge, systemImage: "globe")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(ink)
                                .padding(.horizontal, 20)
                                .frame(minHeight: 42)
                                .background(.white.opacity(0.86), in: Capsule())
                                .overlay(Capsule().strokeBorder(ink.opacity(0.08), lineWidth: 1))
                                .shadow(color: .black.opacity(0.06), radius: 8, y: 3)
                        }
                        .buttonStyle(.plain)
                        .padding(.top, 20)
                        .accessibilityLabel("Voice language \(handsFree.localeBadge)")
                    }
                }
                .frame(maxWidth: .infinity, minHeight: geo.size.height, alignment: .center)
                .padding(.horizontal, 24)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollDisabled(!composerFocused && !showComposerOnHome)
            .scrollIndicators(.hidden)
        }
    }

    private var homeTitle: String {
        if handsFree.isOn {
            if agent.isRunning { return agent.question != nil ? "Needs help" : "Working" }
            return "Listening"
        }
        if case .ready = connection.step { return "Ready to dive?" }
        if case .failed = connection.step { return "Connect your iPhone" }
        return "Connecting…"
    }

    private var homeSubtitle: String {
        if let error = handsFree.error { return error }
        if handsFree.isOn {
            if !handsFree.caption.isEmpty { return handsFree.caption }
            return "Speak naturally — I'll tap, type and open apps for you."
        }
        if case .failed = connection.step {
            return "Open Settings to reconnect, or make sure the iPhone Use WireGuard tunnel is on."
        }
        return "Use your voice to navigate apps."
    }

    /// Red dot on the gear: something in the Settings checklist stops the agent from running.
    private var needsSetup: Bool {
        if llm.problem != nil { return true }
        if case .failed = connection.step { return true }
        return false
    }

    private var isConnected: Bool {
        if case .ready = connection.step { true } else { false }
    }

    private func setMenu(_ open: Bool) {
        if open { composerFocused = false }
        withAnimation(.snappy) { menuOpen = open }
    }

    /// Shows a past run, or for nil the live chat (cleared when nothing is running).
    private func select(_ id: RunRecord.ID?) {
        if id == nil, !agent.isRunning {
            agent.clearConversation()
            if openRun == nil { agent.entries = [] }
        }
        openRun = id == agent.liveRun?.id ? nil : id // the live run shows as the live chat
        setMenu(false)
    }

    /// While running, the composer only answers the agent's question.
    private var composerEnabled: Bool { true }

    private var hasPrompt: Bool {
        !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var canSend: Bool {
        guard composerEnabled else { return false }
        if voice.state == .recording { return true }
        return voice.state == .idle && hasPrompt
    }

    @ViewBuilder
    private var composerMic: some View {
        if composerEnabled && !handsFree.isOn && llm.voiceAvailable {
            MicButton(voice: voice, enabled: llm.voiceAvailable) { finishVoice(send: $0) }
        }
    }

    private var composerSend: some View {
        Button(action: send) {
            Image(systemName: "arrow.up")
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 34, height: 34)
                .background(Circle().fill(canSend ? actionBlue : Color.secondary.opacity(0.35)))
        }
        .disabled(!canSend)
        .accessibilityLabel(agent.question == nil ? "Send" : "Send answer")
    }

    private var composerPlaceholder: String {
        if agent.question != nil { return "Answer" }
        return agent.isRunning ? "Steer the agent…" : "Ask anything"
    }

    @ViewBuilder
    private var composerField: some View {
        if voice.state == .idle {
            TextField(composerPlaceholder, text: $prompt, axis: .vertical)
                .lineLimit(1...6)
                .focused($composerFocused)
                .frame(minHeight: 34)
                .padding(.leading, 6)
        } else {
            Waveform(meter: voice.meter, transcribing: voice.state == .transcribing)
        }
    }

    private var composerRow: some View {
        HStack(alignment: .bottom, spacing: 8) {
            composerField
            composerMic
            composerSend
        }
    }

    private var composerBody: some View {
        composerRow
            .padding(.horizontal, 6)
            .padding(.vertical, 10)
            .padding(.leading, 8)
            .contentShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
            .onTapGesture { composerFocused = true }
            .glass(in: RoundedRectangle(cornerRadius: 26, style: .continuous))
    }

    private var composer: some View {
        composerBody
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
    }

    // Every run starts fresh for the model, so sending always opens the live chat.
    // Mid-run, sending answers the agent's question instead.
    private func send() {
        if voice.state == .recording { return finishVoice(send: true) }
        guard canSend else { return }
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        openRun = nil
        showComposerOnHome = false
        if agent.isRunning {
            if agent.question != nil { agent.answer(text) } else { agent.steer(text) }
        } else {
            agent.run(prompt: text)
        }
        prompt = ""
        composerFocused = false
    }

    private func finishVoice(send: Bool) {
        composerFocused = false
        Task {
            guard let text = await voice.finish(), !text.isEmpty else { return }
            prompt = prompt.isEmpty ? text : prompt + " " + text
            if send { self.send() }
        }
    }
}

/// Live voice status over the composer: waveform, what the model says, what the agent does.
private struct LiveBar: View {
    @ObservedObject var live: LiveVoice
    @ObservedObject var agent: PhoneAgent

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if live.state != .off {
                HStack(spacing: 10) {
                    Image(systemName: "waveform").foregroundStyle(.green)
                    Waveform(meter: live.meter, transcribing: live.state == .connecting)
                }
            }
            // Scrollable, pinned to the newest words as they stream in.
            ScrollView {
                Text(status).font(.footnote).foregroundStyle(live.error != nil && live.state == .off ? .red : .secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 64)
            .fixedSize(horizontal: false, vertical: true)
            .defaultScrollAnchor(.bottom)
            .defaultScrollAnchor(.bottom, for: .sizeChanges)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .glass(in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .padding(.horizontal, 12)
    }

    private var status: String {
        if let error = live.error { return error }
        if live.state == .connecting { return "Connecting…" }
        if !live.caption.isEmpty { return live.caption }
        return agent.isRunning ? "Working…" : "Listening"
    }
}

/// Tap to start (it becomes a stop button), or hold and release to send once transcribed.
private struct MicButton: View {
    @ObservedObject var voice: VoiceRecorder
    let enabled: Bool
    let stop: (_ send: Bool) -> Void
    @State private var pressStart: Date?
    @State private var startedByPress = false

    var body: some View {
        Image(systemName: voice.state == .recording ? "stop.fill" : "mic")
            .font(.system(size: voice.state == .recording ? 13 : 17, weight: .semibold))
            .foregroundStyle(enabled && voice.state != .transcribing ? Color.primary : .secondary)
            .frame(width: 34, height: 34)
            .background(Circle().fill(voice.state == .recording ? Color(.secondarySystemFill) : .clear))
            .contentShape(Circle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    guard enabled, pressStart == nil else { return }
                    pressStart = .now
                    startedByPress = voice.state == .idle
                    if startedByPress { Task { await voice.start() } }
                }
                .onEnded { _ in
                    guard let start = pressStart else { return }
                    pressStart = nil
                    let held = Date.now.timeIntervalSince(start) > 0.4
                    if voice.state == .recording, !startedByPress || held { stop(startedByPress && held) }
                })
            .accessibilityLabel(voice.state == .recording ? "Stop recording" : "Record voice prompt")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction {
                if voice.state == .recording { stop(false) } else if enabled { Task { await voice.start() } }
            }
    }
}

/// Live input levels in place of the text field while recording, newest on the right.
private struct Waveform: View {
    @ObservedObject var meter: LevelMeter
    let transcribing: Bool

    var body: some View {
        // Bars sit in an overlay so a full row can't widen the composer.
        Color.clear
            .frame(maxWidth: .infinity)
            .frame(height: 34)
            .overlay(alignment: .trailing) {
                // Always a full row (silent dots first), so bars never shift sideways as it fills.
                let row = Array(repeating: 0, count: max(0, VoiceRecorder.levelCount - meter.levels.count)) + meter.levels
                HStack(spacing: 2) {
                    ForEach(Array(row.enumerated()), id: \.offset) { _, level in
                        Capsule().frame(width: 3, height: 3 + CGFloat(level) * 24)
                    }
                }
                .foregroundStyle(transcribing ? .tertiary : .primary)
            }
            .clipped()
            .overlay { if transcribing { ProgressView() } }
            .animation(.linear(duration: 0.08), value: meter.levels)
    }
}

/// The drawer behind the chat: past runs, newest first, plus new chat and settings.
private struct ChatList: View {
    @ObservedObject var agent: PhoneAgent
    let width: CGFloat
    let openRun: RunRecord.ID?
    let select: (RunRecord.ID?) -> Void
    let reuse: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("History")
                .font(.largeTitle.bold())
                .padding(.horizontal, 20)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(agent.history) { run in
                        Button { select(run.id) } label: {
                            Text(run.prompt)
                                .lineLimit(1)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 12)
                                .background(
                                    run.id == (openRun ?? agent.liveRun?.id) ? Color(.secondarySystemFill) : .clear,
                                    in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                                )
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.haptic(.plain))
                        .contextMenu {
                            Button("Use Prompt", systemImage: "arrow.uturn.left") { reuse(run.prompt) }
                            Button("Delete", systemImage: "trash", role: .destructive) {
                                if openRun == run.id { select(nil) }
                                agent.deleteRun(run.id)
                            }
                        }
                    }
                }
                .padding(.horizontal, 8)
            }
            .overlay {
                if agent.history.isEmpty { Text("No sessions yet").foregroundStyle(.secondary) }
            }
            Spacer(minLength: 0)
            Text("iPhone Use v\(AppVersion.display)")
                .font(.caption2.monospaced())
                .foregroundStyle(.tertiary)
                .padding(.horizontal, 20)
                .padding(.bottom, 6)
        }
        .padding(.vertical, 8)
        .frame(width: width, alignment: .leading)
    }
}

private struct ChatRow: View {
    let entry: ChatEntry

    var body: some View {
        switch entry.kind {
        case .user:
            Text(entry.text)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Color(.secondarySystemFill), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.leading, 48)
                .textSelection(.enabled)
        case .assistant:
            Text(entry.text).textSelection(.enabled)
        case .step:
            Text(entry.text)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
    }
}

/// The drawer swipe, in UIKit because a SwiftUI DragGesture can't yield to scroll views:
/// it starts only on a mostly horizontal swipe, runs alongside vertical scrolling, and lets
/// a sideways scroll view under the finger (a step carousel) take the swipe instead.
private struct DrawerPan: UIGestureRecognizerRepresentable {
    let changed: (CGFloat) -> Void
    let ended: (_ x: CGFloat, _ velocity: CGFloat) -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.delegate = context.coordinator
        return pan
    }

    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
        let x = pan.translation(in: pan.view).x
        switch pan.state {
        case .began, .changed: changed(x)
        case .ended, .cancelled: ended(x, pan.velocity(in: pan.view).x)
        default: break
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
            guard let pan = g as? UIPanGestureRecognizer else { return true }
            let v = pan.velocity(in: pan.view)
            return abs(v.x) > abs(v.y)
        }

        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            true
        }

        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRequireFailureOf other: UIGestureRecognizer) -> Bool {
            guard let scroll = other.view as? UIScrollView, other === scroll.panGestureRecognizer else { return false }
            return scroll.contentSize.width > scroll.bounds.width + 1
        }
    }
}

/// A run's steps side by side, newest on the right and kept in view.
private struct StepCarousel: View {
    let steps: [ChatEntry]
    @State private var viewing: ChatEntry.ID?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Steps").font(.headline)
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    // ponytail: non-lazy so cards keep their fade state; fine for maxSteps-sized runs.
                    HStack(alignment: .top, spacing: 14) {
                        ForEach(steps) { step in StepCard(entry: step, open: { viewing = step.id }).id(step.id) }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 4)
                }
                .padding(.horizontal, -16) // bleed to the screen edges
                .onAppear { proxy.scrollTo(steps.last?.id, anchor: .trailing) }
                .onChange(of: steps.count) {
                    withAnimation(.easeOut(duration: 0.4)) { proxy.scrollTo(steps.last?.id, anchor: .trailing) }
                }
            }
        }
        .padding(.vertical, 12)
        .fullScreenCover(isPresented: Binding(get: { viewing != nil }, set: { if !$0 { viewing = nil } })) {
            ShotViewer(shots: steps.filter { $0.shot == true }, selection: $viewing)
        }
    }
}

/// Full screen screenshots of a run, swiped left and right, dots on top for position.
private struct ShotViewer: View {
    let shots: [ChatEntry]
    @Binding var selection: ChatEntry.ID?
    @Environment(\.dismiss) private var dismiss
    @State private var pull: CGFloat = 0 // swipe down to close

    var body: some View {
        let index = shots.firstIndex { $0.id == selection } ?? 0
        VStack(spacing: 12) {
            ZStack {
                if shots.count <= 20 {
                    HStack(spacing: 6) {
                        ForEach(shots.indices, id: \.self) { i in
                            Circle()
                                .fill(.primary.opacity(i == index ? 1 : 0.25))
                                .frame(width: 7, height: 7)
                        }
                    }
                    .animation(.snappy, value: index)
                } else {
                    Text("\(index + 1) / \(shots.count)").font(.footnote.monospacedDigit().bold())
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .glass(in: Capsule())
            .frame(maxWidth: .infinity)
            .overlay(alignment: .trailing) {
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 44, height: 44)
                        .glass(in: Circle())
                }
                .buttonStyle(.haptic(.plain))
                .accessibilityLabel("Close")
            }
            .padding(.horizontal, 20)

            TabView(selection: $selection) {
                ForEach(shots) { shot in
                    VStack(spacing: 14) {
                        if let image = UIImage(contentsOfFile: shot.shotURL.path) {
                            Image(uiImage: image)
                                .resizable()
                                .scaledToFit()
                                .overlay { TouchMarks(touches: shot.touches, size: 34) }
                                .clipShape(RoundedRectangle(cornerRadius: 32, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 32, style: .continuous).stroke(Color(.separator), lineWidth: 0.5))
                                .shadow(color: .black.opacity(0.2), radius: 20, y: 8)
                        }
                        Text(shot.text)
                            .font(.footnote.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                    }
                    .padding(.horizontal, 32)
                    .padding(.bottom, 8)
                    .tag(Optional(shot.id))
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .offset(y: pull)
            .scaleEffect(1 - min(pull, 300) / 1500)
            .simultaneousGesture(
                DragGesture(minimumDistance: 20)
                    .onChanged { g in
                        if g.translation.height > abs(g.translation.width) { pull = g.translation.height }
                    }
                    .onEnded { g in
                        if pull > 120 || g.predictedEndTranslation.height > 400 && pull > 0 { dismiss() }
                        else { withAnimation(.snappy) { pull = 0 } }
                    }
            )
        }
        .presentationBackground(.ultraThinMaterial) // the chat shows through, blurred
    }
}

private struct StepCard: View {
    let entry: ChatEntry
    let open: () -> Void
    @State private var image: UIImage?
    @State private var shown = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if entry.shot == true {
                Group {
                    if let image { Image(uiImage: image).resizable() } else { Color(.secondarySystemFill) }
                }
                .aspectRatio(9 / 19.5, contentMode: .fit)
                .overlay { TouchMarks(touches: entry.touches, size: 16) }
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color(.separator), lineWidth: 0.5))
                .onTapGesture { tapHaptic(); open() }
            }
            Text(entry.text)
                .font(.caption.monospaced())
                .lineLimit(3)
            if let thought = entry.thought {
                Text(thought).font(.caption).foregroundStyle(.secondary).lineLimit(4)
            }
        }
        .frame(width: 150, alignment: .leading)
        .textSelection(.enabled)
        .opacity(shown ? 1 : 0)
        .offset(y: shown ? 0 : 12)
        .scaleEffect(shown ? 1 : 0.95)
        .onAppear { withAnimation(.easeOut(duration: 0.45)) { shown = true } }
        .task { if entry.shot == true { image = UIImage(contentsOfFile: entry.shotURL.path) } }
    }
}

/// Where a step touched the screen: a ring per point, joined by a line for a swipe.
private struct TouchMarks: View {
    let touches: [CGPoint]?
    let size: CGFloat

    var body: some View {
        GeometryReader { geo in
            let points = (touches ?? []).map { CGPoint(x: $0.x * geo.size.width, y: $0.y * geo.size.height) }
            if points.count > 1 {
                Path { $0.addLines(points) }.stroke(.red, style: StrokeStyle(lineWidth: size / 6, lineCap: .round))
            }
            ForEach(points.indices, id: \.self) { i in
                Circle()
                    .fill(.red.opacity(0.3))
                    .stroke(.red, lineWidth: size / 8)
                    .frame(width: size, height: size)
                    .position(points[i])
            }
        }
        .allowsHitTesting(false)
    }
}

private struct BadgeDot: View {
    var body: some View {
        Circle().fill(.red).frame(width: 9, height: 9).offset(x: 3, y: -3)
    }
}

/// Typing indicator shown while the agent works.
private struct PulsingDots: View {
    @State private var on = false

    var body: some View {
        HStack(spacing: 6) {
            ForEach(0..<3) { i in
                Circle()
                    .frame(width: 8, height: 8)
                    .foregroundStyle(.secondary)
                    .scaleEffect(on ? 1 : 0.5)
                    .opacity(on ? 1 : 0.3)
                    .animation(.easeInOut(duration: 0.6).repeatForever().delay(Double(i) * 0.2), value: on)
            }
        }
        .padding(.vertical, 6)
        .onAppear { on = true }
    }
}

private extension View {
    /// Liquid Glass behind the content, so it doesn't wash out solid controls (the black send button).
    func glass(in shape: some Shape) -> some View {
        background { Color.clear.glassEffect(.regular, in: shape) }
    }
}

/// iOS refuses new connections to this iPhone over cellular data; see Connection.blockedByCellular.
private struct CellularHelpView: View {
    let connect: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("iOS blocks connecting to this iPhone over cellular data. Join a Wi-Fi network, or turn cellular data off while connecting: once connected, it can go back on.")
                }
                Section("Option 1") {
                    Text("Turn off Cellular Data in Control Center, then:")
                    Button("Connect") { connect() }
                }
                Section {
                    Link(destination: CellularShortcut.installURL) {
                        Label("Install Cellular Toggle Shortcut", systemImage: "square.and.arrow.down")
                    }
                    Button("Connect") { connect() }
                } header: {
                    Text("Option 2")
                } footer: {
                    Text("Add the shortcut once. The app then turns cellular data off and back on by itself while connecting.")
                }
            }
            .navigationTitle("On Cellular")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Close") { dismiss() } }
        }
        .presentationDetents([.medium, .large])
    }
}

private struct ConnectionStatus: View {
    @ObservedObject var connection: Connection
    let openSettings: () -> Void
    @State private var showCellularHelp = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            switch connection.step {
            case .idle:
                Image(systemName: "circle").foregroundStyle(.secondary)
                Text("Not connected").foregroundStyle(.secondary)
            case .working(let message):
                // No text baseline of its own: put its centre on the text's first line.
                ProgressView().controlSize(.mini)
                    .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
                Text(message).foregroundStyle(.secondary)
            case .ready:
                Image(systemName: "circle.fill").foregroundStyle(.green)
                Text("Connected to this iPhone")
            case .failed(let message):
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(message).foregroundStyle(.secondary)
            }
            Spacer()
            if showsConnect {
                // Without a pairing file, connecting fails instantly with the same message: send to Settings instead.
                if connection.hasPairingFile {
                    Button("Connect") { connect() }
                        .buttonStyle(.haptic(.bordered))
                        .controlSize(.small)
                } else {
                    Button("Set Up", action: openSettings)
                        .buttonStyle(.haptic(.bordered))
                        .controlSize(.small)
                }
            }
        }
        .font(.footnote)
        .sheet(isPresented: $showCellularHelp) {
            CellularHelpView {
                showCellularHelp = false
                connect()
            }
        }
    }

    /// Opens the cellular help sheet when the attempt fails on cellular data.
    private func connect() {
        Task {
            await connection.connect(force: true, userInitiated: true)
            showCellularHelp = connection.blockedByCellular
        }
    }

    private var showsConnect: Bool {
        switch connection.step {
        case .idle, .failed: true
        case .working, .ready: false
        }
    }
}
