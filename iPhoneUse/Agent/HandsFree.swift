//
//  HandsFree.swift
//  iPhoneUse
//
//  Open-mic voice mode using Apple's on-device speech recognition and
//  AVSpeechSynthesizer. The agent loop (screenshot -> OpenCode Go / any
//  OpenAI-compatible vision model -> tap/swipe/type) stays the same.
//
//  - continuous recognition, auto-submits after a short silence
//  - safe "open <app>" commands launch before the sentence ends
//  - "stop" / "توقف" cancels the agent or the spoken answer
//  - speaking while the agent works redirects it
//  - answers to ask_user_question are captured by voice
//

import AVFoundation
import AppIntents
import Combine
import Foundation
import Speech
import SwiftUI

/// Thread-safe holder so the audio tap can feed both language lanes without touching the main actor.
final class SpeechRequestBox: @unchecked Sendable {
    private let lock = NSLock()
    private var english: SFSpeechAudioBufferRecognitionRequest?
    private var arabic: SFSpeechAudioBufferRecognitionRequest?

    func set(_ request: SFSpeechAudioBufferRecognitionRequest?, arabic lane: Bool) {
        lock.lock()
        if lane { arabic = request } else { english = request }
        lock.unlock()
    }

    func clear() {
        lock.lock()
        english = nil
        arabic = nil
        lock.unlock()
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        let en = english
        let ar = arabic
        lock.unlock()
        en?.append(buffer)
        ar?.append(buffer)
    }
}

final class InputLevelBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Float = 0

    func set(_ value: Float) {
        lock.lock()
        self.value = value
        lock.unlock()
    }

    func get() -> Float {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private final class SpeechDelegate: NSObject, AVSpeechSynthesizerDelegate {
    var onFinish: (@Sendable (String) -> Void)?

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        onFinish?(utterance.speechString)
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        onFinish?(utterance.speechString)
    }
}

@MainActor
final class HandsFree: ObservableObject {
    static let shared = HandsFree()

    static let localeChoices = ["en-US", "ar-SA", "auto"]
    static let autoLanguageLabel = "English + Arabic (auto)"

    @Published var locale: String {
        didSet {
            guard locale != oldValue else { return }
            UserDefaults.standard.set(locale, forKey: "handsFreeLocale")
        }
    }
    @Published private(set) var isOn = false
    @Published private(set) var isSpeaking = false
    @Published private(set) var transcript = ""
    @Published private(set) var caption = ""
    @Published private(set) var error: String?
    let meter = LevelMeter()

    /// English and Arabic lanes run together on the same audio; the more confident
    /// transcript wins, so the owner never switches a language setting.
    private var recognizer: SFSpeechRecognizer?
    private var arabicRecognizer: SFSpeechRecognizer?
    private var engine = AVAudioEngine()
    private let synthesizer = AVSpeechSynthesizer()
    private let speechDelegate = SpeechDelegate()
    private let requestBox = SpeechRequestBox()
    private let levelBox = InputLevelBox()
    private var enRequest: SFSpeechAudioBufferRecognitionRequest?
    private var arRequest: SFSpeechAudioBufferRecognitionRequest?
    private var enTask: SFSpeechRecognitionTask?
    private var arTask: SFSpeechRecognitionTask?
    private var enText = ""
    private var arText = ""
    private var enConfidence = 0.0
    private var arConfidence = 0.0
    private var enAlive = false
    private var arAlive = false
    private var enRestartScheduled = false
    private var arRestartScheduled = false
    private var enLaneRun = 0
    private var arLaneRun = 0
    private var turnBaseWords = 0
    private var sessionInterrupted = false
    private var lastAudioRestart = Date.distantPast
    private var lastHeartbeat = Date.distantPast
    private var tapInstalled = false
    private var generation = 0

    private var prefixText = ""
    private var latestPartial = ""
    private var lastObservedText = ""
    private var lastChange: Date?
    private var submittedForCurrent = false

    private var silenceTimer: Timer?
    private var rollTimer: Timer?
    private var restartScheduled = false

    private var earlyBundle: String?
    private var earlyAppName: String?
    private var earlyMatchedName: String?
    private var pendingBarge: String?
    private var bargeQueued = false
    private var suppressNextOutcomeSpeech = false
    private var lastSpokenQuestion: String?
    private var currentSpeechText = ""
    private var wasRunning = false
    private var lastSteerText = ""
    private var lastSteerAt = Date.distantPast
    /// One chat for this hands-free session; follow-up utterances continue it.
    private var voiceRunID: UUID?
    private var cancellables = Set<AnyCancellable>()

    private var appIndex: [String: String] = [:] // normalized name -> bundle id
    private var indexBuilt = false

    /// Apps we can open before the model answers, in English and Arabic.
    private static let builtinApps: [(bundle: String, names: [String])] = [
        ("com.apple.Preferences", ["Settings", "الإعدادات", "اعدادات"]),
        ("com.apple.calculator", ["Calculator", "الآلة الحاسبة", "الحاسبة", "آلة حاسبة"]),
        ("com.apple.mobilenotes", ["Notes", "الملاحظات", "ملاحظات"]),
        ("com.apple.MobileSMS", ["Messages", "الرسائل", "رسائل"]),
        ("net.whatsapp.WhatsApp", ["WhatsApp", "واتساب", "واتس اب"]),
        ("ph.telegra.Telegraph", ["Telegram", "تيليجرام", "تلقرام", "تليجرام"]),
        ("com.apple.mobilesafari", ["Safari", "سفاري"]),
        ("com.apple.camera", ["Camera", "الكاميرا", "كاميرا"]),
        ("com.apple.mobileslideshow", ["Photos", "الصور", "صور"]),
        ("com.apple.mobiletimer", ["Clock", "الساعة", "ساعة"]),
        ("com.apple.mobilecal", ["Calendar", "التقويم", "تقويم"]),
        ("com.apple.MobileAddressBook", ["Contacts", "جهات الاتصال"]),
        ("com.apple.DocumentsApp", ["Files", "الملفات", "ملفات"]),
        ("com.apple.Maps", ["Maps", "الخرائط", "خرائط"]),
        ("com.apple.weather", ["Weather", "الطقس", "طقس"]),
        ("com.apple.reminders", ["Reminders", "التذكيرات", "تذكيرات"]),
        ("com.apple.mobilephone", ["Phone", "الهاتف", "هاتف"]),
        ("com.apple.AppStore", ["App Store", "متجر التطبيقات", "آب ستور"]),
        ("com.google.ios.youtube", ["YouTube", "يوتيوب"]),
        ("com.google.chrome.ios", ["Chrome", "كروم"]),
        ("com.google.Gmail", ["Gmail", "جيميل"]),
        ("com.apple.Translate", ["Translate", "ترجمة", "الترجمة"]),
        ("com.apple.Health", ["Health", "الصحة"]),
        ("com.apple.Passbook", ["Wallet", "المحفظة", "محفظة"]),
        ("com.zhiliaoapp.musically", ["TikTok", "تيك توك", "تيكتوك"]),
        ("com.burbn.instagram", ["Instagram", "انستقرام", "إنستغرام"]),
        ("com.atebits.Tweetie2", ["X", "تويتر"]),
        ("com.toyopagroup.picaboo", ["Snapchat", "سناب شات"]),
    ]

    private static let stopWords: Set<String> = [
        "stop", "cancel", "wait", "halt", "enough",
        "توقف", "توقفي", "وقف", "اوقف", "أوقف", "الغاء", "إلغاء", "خلاص", "كفى", "كفاية",
    ]

    private init() {
        let saved = UserDefaults.standard.string(forKey: "handsFreeLocale") ?? "en-US"
        locale = Self.localeChoices.contains(saved) ? saved : "en-US"
        recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
        arabicRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "ar-SA"))
        speechDelegate.onFinish = { [weak self] text in
            Task { @MainActor [weak self] in self?.speechFinished(text) }
        }
        synthesizer.delegate = speechDelegate

        PhoneAgent.shared.$question
            .compactMap { $0 }
            .sink { [weak self] question in
                Task { @MainActor [weak self] in self?.questionChanged(question) }
            }
            .store(in: &cancellables)

        PhoneAgent.shared.$isRunning
            .sink { [weak self] running in
                Task { @MainActor [weak self] in self?.runningChanged(running) }
            }
            .store(in: &cancellables)

        NotificationCenter.default.addObserver(
            self, selector: #selector(handleInterruption(_:)),
            name: AVAudioSession.interruptionNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleRouteChange(_:)),
            name: AVAudioSession.routeChangeNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleMediaReset(_:)),
            name: AVAudioSession.mediaServicesWereResetNotification, object: nil
        )
    }

    // MARK: Public control

    func toggle() async {
        if isOn { stop() } else { await start() }
    }

    func start() async {
        guard !isOn else { return }
        error = nil
        guard await AVAudioApplication.requestRecordPermission() else {
            error = "Allow microphone access in Settings to talk hands-free."
            return
        }
        let status: SFSpeechRecognizerAuthorizationStatus = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
        guard status == .authorized else {
            error = "Allow Speech Recognition in Settings to talk hands-free."
            return
        }
        recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
        arabicRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "ar-SA"))
        guard (recognizer?.isAvailable ?? false) || (arabicRecognizer?.isAvailable ?? false) else {
            error = "Speech recognition isn't available right now. Check that Siri & Dictation are on."
            return
        }

        BackgroundAudioManager.shared.suspended = true
        sessionInterrupted = false
        isOn = true
        do {
            try configureSession()
            resetRecognition(keepPrefix: false)
            try startEngine()
        } catch {
            isOn = false
            BackgroundAudioManager.shared.suspended = false
            self.error = "Audio failed: \(error.localizedDescription)"
            return
        }

        wasRunning = PhoneAgent.shared.isRunning
        voiceRunID = nil
        PhoneAgent.shared.beginListeningActivity()
        submittedForCurrent = false
        bargeQueued = false
        pendingBarge = nil
        suppressNextOutcomeSpeech = false
        startTimers()
        refreshApps()
        log("started languages=en-US+ar-SA en=\(recognizer?.isAvailable ?? false)/onDevice=\(recognizer?.supportsOnDeviceRecognition ?? false) ar=\(arabicRecognizer?.isAvailable ?? false)/onDevice=\(arabicRecognizer?.supportsOnDeviceRecognition ?? false)")

        if !Connection.shared.isReady {
            Task { [weak self] in
                await Connection.shared.connect()
                await MainActor.run { self?.refreshApps() }
            }
        }
    }

    func stop() {
        guard isOn else { return }
        isOn = false
        voiceRunID = nil
        isSpeaking = false
        currentSpeechText = ""
        synthesizer.stopSpeaking(at: .immediate)
        silenceTimer?.invalidate()
        silenceTimer = nil
        rollTimer?.invalidate()
        rollTimer = nil
        generation += 1
        enTask?.cancel()
        arTask?.cancel()
        enTask = nil
        arTask = nil
        enRequest?.endAudio()
        arRequest?.endAudio()
        enRequest = nil
        arRequest = nil
        requestBox.clear()
        enText = ""
        arText = ""
        enConfidence = 0
        arConfidence = 0
        enAlive = false
        arAlive = false
        enRestartScheduled = false
        arRestartScheduled = false
        turnBaseWords = 0
        sessionInterrupted = false
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        engine.stop()
        engine = AVAudioEngine()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        BackgroundAudioManager.shared.suspended = false
        PhoneAgent.shared.stop()
        PhoneAgent.shared.endListeningActivity()
        clearTurn()
        caption = ""
        transcript = ""
        log("stopped")
    }

    // MARK: Audio

    private func configureSession() throws {
        let session = AVAudioSession.sharedInstance()
        // mixWithOthers keeps the microphone usable while other apps (TikTok, music,
        // calls on speaker) play or grab audio, instead of tearing the engine down.
        try session.setCategory(.playAndRecord, mode: .voiceChat,
                                options: [.defaultToSpeaker, .mixWithOthers])
        try session.setActive(true)
    }

    private func startEngine() throws {
        if !tapInstalled {
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            let requestBox = self.requestBox
            let levelBox = self.levelBox
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
                requestBox.append(buffer)
                if let level = Self.level(of: buffer) { levelBox.set(level) }
            }
            tapInstalled = true
        }
        engine.prepare()
        try engine.start()
    }

    nonisolated private static func level(of buffer: AVAudioPCMBuffer) -> Float? {
        guard let data = buffer.floatChannelData?[0] else { return nil }
        let count = Int(buffer.frameLength)
        guard count > 0 else { return nil }
        let step = max(1, count / 128)
        var sum: Float = 0
        var n = 0
        var i = 0
        while i < count {
            let v = data[i]
            sum += v * v
            n += 1
            i += step
        }
        guard n > 0 else { return nil }
        let rms = sqrt(sum / Float(n))
        return max(0, min(1, (20 * log10(max(rms, 1e-6)) + 50) / 50))
    }

    @objc private func handleInterruption(_ notification: Notification) {
        guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        Task { @MainActor [weak self] in
            guard let self, self.isOn else { return }
            switch type {
            case .began:
                self.sessionInterrupted = true
                self.log("audio interrupted")
            case .ended:
                self.sessionInterrupted = false
                self.log("audio interruption ended")
                self.restartAudio(reason: "interruption ended")
            @unknown default:
                break
            }
        }
    }

    @objc private func handleRouteChange(_ notification: Notification) {
        Task { @MainActor [weak self] in
            guard let self, self.isOn else { return }
            let raw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            let reason = raw.flatMap { AVAudioSession.RouteChangeReason(rawValue: $0) }
            self.log("route change: \(String(describing: reason))")
            if !self.engine.isRunning { self.restartAudio(reason: "route change") }
        }
    }

    @objc private func handleMediaReset(_ notification: Notification) {
        Task { @MainActor [weak self] in
            guard let self, self.isOn else { return }
            self.log("media services reset")
            self.restartAudio(reason: "media services reset")
        }
    }

    /// Rebuild the audio engine and both recognition lanes after an interruption,
    /// route change, or call/TikTok grabbing the audio session.
    private func restartAudio(reason: String) {
        guard isOn else { return }
        let now = Date()
        guard now.timeIntervalSince(lastAudioRestart) > 1.2 else { return }
        lastAudioRestart = now
        log("audio restart (\(reason))")
        BackgroundAudioManager.shared.suspended = true
        engine.stop()
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        engine = AVAudioEngine()
        recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
        arabicRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "ar-SA"))
        do {
            try configureSession()
            resetRecognition(keepPrefix: false)
            try startEngine()
            log("audio restarted")
        } catch {
            log("audio restart failed: \(error.localizedDescription)")
        }
    }

    // MARK: Recognition

    private func resetRecognition(keepPrefix: Bool) {
        generation += 1
        let currentGeneration = generation
        enTask?.cancel()
        arTask?.cancel()
        enTask = nil
        arTask = nil
        enRequest?.endAudio()
        arRequest?.endAudio()
        enRequest = nil
        arRequest = nil
        requestBox.clear()
        enRestartScheduled = false
        arRestartScheduled = false
        if keepPrefix {
            prefixText += latestPartial
        } else {
            prefixText = ""
        }
        latestPartial = ""
        transcript = prefixText
        lastObservedText = transcript
        lastChange = nil
        submittedForCurrent = false
        enText = ""
        arText = ""
        enConfidence = 0
        arConfidence = 0
        enAlive = false
        arAlive = false
        enRestartScheduled = false
        arRestartScheduled = false
        enLaneRun += 1
        arLaneRun += 1
        turnBaseWords = 0

        guard isOn else { return }
        startLane(arabic: false, generation: currentGeneration)
        startLane(arabic: true, generation: currentGeneration)
        if !enAlive && !arAlive {
            scheduleRestart(after: 1.0)
        }
    }

    /// Starts one language lane on the shared audio tap. Called both for a full reset
    /// and independently when a single lane ends on silence or an error, so the other
    /// language keeps listening without interruption.
    private func startLane(arabic: Bool, generation currentGeneration: Int) {
        let laneRecognizer = arabic ? arabicRecognizer : recognizer
        guard let laneRecognizer, laneRecognizer.isAvailable else {
            if arabic { arAlive = false } else { enAlive = false }
            return
        }
        if arabic {
            arLaneRun += 1
            arTask?.cancel()
            arTask = nil
            arRequest?.endAudio()
            arRequest = nil
            arText = ""
            arConfidence = 0
        } else {
            enLaneRun += 1
            enTask?.cancel()
            enTask = nil
            enRequest?.endAudio()
            enRequest = nil
            enText = ""
            enConfidence = 0
        }
        let laneRun = arabic ? arLaneRun : enLaneRun
        let request = makeRequest(for: laneRecognizer)
        requestBox.set(request, arabic: arabic)
        if arabic {
            arRequest = request
            arAlive = true
        } else {
            enRequest = request
            enAlive = true
        }
        let task = laneRecognizer.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor [weak self] in
                guard let self, self.generation == currentGeneration,
                      (arabic ? self.arLaneRun : self.enLaneRun) == laneRun else { return }
                self.handle(result: result, error: error, arabic: arabic)
            }
        }
        if arabic { arTask = task } else { enTask = task }
    }

    private func scheduleLaneRestart(arabic: Bool, after delay: Double) {
        guard isOn else { return }
        let scheduledGeneration = generation
        if arabic {
            if arRestartScheduled { return }
            arRestartScheduled = true
        } else {
            if enRestartScheduled { return }
            enRestartScheduled = true
        }
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(delay * 1000)))
            await MainActor.run { [weak self] in
                guard let self else { return }
                if arabic { self.arRestartScheduled = false } else { self.enRestartScheduled = false }
                guard self.isOn, self.generation == scheduledGeneration else { return }
                self.startLane(arabic: arabic, generation: scheduledGeneration)
            }
        }
    }

    private func makeRequest(for recognizer: SFSpeechRecognizer) -> SFSpeechAudioBufferRecognitionRequest {
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        request.addsPunctuation = true
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        if !appIndex.isEmpty {
            request.contextualStrings = Array(appIndex.keys.prefix(200))
        }
        return request
    }

    private func handle(result: SFSpeechRecognitionResult?, error: Error?, arabic: Bool) {
        if let result {
            let transcription = result.bestTranscription
            let text = transcription.formattedString
            let confidence = Self.averageConfidence(transcription)
            if arabic {
                arText = text
                arConfidence = confidence
            } else {
                enText = text
                enConfidence = confidence
            }
            if let chosen = chooseTranscript() {
                latestPartial = chosen
            }
            let words = latestPartial.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" })
            let fresh: String
            if turnBaseWords > 0 {
                fresh = words.count > turnBaseWords
                    ? words.dropFirst(turnBaseWords).joined(separator: " ")
                    : ""
            } else {
                fresh = latestPartial
            }
            let combined = (prefixText + fresh).trimmingCharacters(in: .whitespacesAndNewlines)
            if combined != transcript {
                transcript = combined
            }
            if result.isFinal {
                finishTurnIfPossible(force: true)
                if arabic { arAlive = false } else { enAlive = false }
                scheduleLaneRestart(arabic: arabic, after: 0.15)
            }
        }
        if let error, isOn {
            if arabic { arAlive = false } else { enAlive = false }
            let code = (error as NSError).code
            let silent = code == 203 || error.localizedDescription.localizedCaseInsensitiveContains("no speech")
            if !silent {
                log("speech error \(arabic ? "ar" : "en") (code \(code)): \(error.localizedDescription)")
            }
            scheduleLaneRestart(arabic: arabic, after: silent ? 0.2 : 0.8)
        }
    }

    private static func averageConfidence(_ transcription: SFTranscription) -> Double {
        let segments = transcription.segments
        guard !segments.isEmpty else { return 0 }
        var weighted = 0.0
        var total = 0.0
        for segment in segments {
            let weight = Double(max(1, segment.substring.count))
            weighted += Double(segment.confidence) * weight
            total += weight
        }
        return total > 0 ? weighted / total : 0
    }

    private static func containsArabic(_ text: String) -> Bool {
        text.unicodeScalars.contains {
            (0x0600...0x06FF).contains($0.value) || (0x0750...0x077F).contains($0.value)
                || (0x08A0...0x08FF).contains($0.value) || (0xFB50...0xFDFF).contains($0.value)
                || (0xFE70...0xFEFF).contains($0.value)
        }
    }

    /// Picks the lane whose transcript is most confident and script-consistent. The
    /// owner can switch between English and Arabic from one utterance to the next
    /// without touching Settings.
    private func chooseTranscript() -> String? {
        let e = enText.trimmingCharacters(in: .whitespacesAndNewlines)
        let a = arText.trimmingCharacters(in: .whitespacesAndNewlines)
        if e.isEmpty && a.isEmpty { return nil }
        if e.isEmpty { return a }
        if a.isEmpty { return e }
        let eArabic = Self.containsArabic(e)
        let aArabic = Self.containsArabic(a)
        let eWords = e.split(separator: " ").count
        let aWords = a.split(separator: " ").count
        let enScore = enConfidence + (eArabic ? 0.02 : 0.08) + min(0.05, Double(eWords) * 0.005)
        let arScore = arConfidence + (aArabic ? 0.08 : 0.02) + min(0.05, Double(aWords) * 0.005)
        return arScore > enScore ? a : e
    }

    private var laneSummary: String {
        let e = enText.trimmingCharacters(in: .whitespacesAndNewlines)
        let a = arText.trimmingCharacters(in: .whitespacesAndNewlines)
        return "lanes en \(String(format: "%.2f", enConfidence)) \"\(e.prefix(80))\" | ar \(String(format: "%.2f", arConfidence)) \"\(a.prefix(80))\""
    }

    private func scheduleRestart(after delay: Double) {
        guard isOn, !restartScheduled else { return }
        restartScheduled = true
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(delay * 1000)))
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.restartScheduled = false
                guard self.isOn else { return }
                self.resetRecognition(keepPrefix: true)
            }
        }
    }

    // MARK: Timers

    private func startTimers() {
        silenceTimer?.invalidate()
        rollTimer?.invalidate()
        let silence = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.tick() }
        }
        RunLoop.main.add(silence, forMode: .common)
        silenceTimer = silence

        let roll = Timer(timeInterval: 45, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.rollRecognition() }
        }
        RunLoop.main.add(roll, forMode: .common)
        rollTimer = roll
    }

    private func tick() {
        guard isOn else { return }
        let level = levelBox.get()
        meter.levels = (meter.levels + [level]).suffix(VoiceRecorder.levelCount)

        if !engine.isRunning {
            let retryInterval = sessionInterrupted ? 3.0 : 1.2
            if Date().timeIntervalSince(lastAudioRestart) > retryInterval {
                restartAudio(reason: sessionInterrupted ? "interruption held" : "engine stopped")
            }
        }
        if Date().timeIntervalSince(lastHeartbeat) > 5 {
            lastHeartbeat = Date()
            log("alive engine=\(engine.isRunning) interrupted=\(sessionInterrupted) en=\(enAlive)/\(String(format: "%.2f", enConfidence)) ar=\(arAlive)/\(String(format: "%.2f", arConfidence))")
        }

        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        if text != lastObservedText {
            lastObservedText = text
            lastChange = Date()
            if !text.isEmpty {
                if checkStop(text) { return }
                if !PhoneAgent.shared.isRunning && !isSpeaking {
                    checkEarlyOpen(text)
                }
            }
        }
        guard !text.isEmpty, let lastChange else { return }
        let quiet = Date().timeIntervalSince(lastChange)

        // While the agent works, speech steers the same run right away; the loop
        // picks the message up before its next step. 0.5 s keeps "go home" snappy
        // without chopping normal sentences into fragments.
        if PhoneAgent.shared.isRunning && PhoneAgent.shared.question == nil && !isSpeaking {
            if quiet > 0.5, !bargeQueued {
                bargeQueued = true
                let words = normalized(text).split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                let singleWordCommand = words.count == 1 && ["home", "back", "الرئيسية", "رجوع", "هوم", "بيت"].contains(String(words[0]))
                if words.count < 2 && !singleWordCommand {
                    // Fragments like "On", "Use", "TLC" are microphone noise, not steering.
                    log("ignored fragment: \(text)")
                    commitTurn()
                    return
                }
                if text == lastSteerText, Date().timeIntervalSince(lastSteerAt) < 3 {
                    commitTurn()
                    return
                }
                lastSteerText = text
                lastSteerAt = Date()
                log("steer: \(text) | \(laneSummary)")
                PhoneAgent.shared.steer(text)
                commitTurn()
            }
            return
        }
        if isSpeaking { return }

        let threshold = PhoneAgent.shared.question != nil ? 0.55 : 0.75
        if quiet > threshold {
            finishTurnIfPossible(force: false)
        }
    }

    private func rollRecognition() {
        guard isOn else { return }
        if PhoneAgent.shared.isRunning && PhoneAgent.shared.question == nil {
            resetRecognition(keepPrefix: false)
        } else if !isSpeaking {
            resetRecognition(keepPrefix: true)
        }
    }

    private func finishTurnIfPossible(force: Bool) {
        guard isOn, !submittedForCurrent, !isSpeaking else { return }
        var text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if PhoneAgent.shared.isRunning {
            if PhoneAgent.shared.question != nil {
                submittedForCurrent = true
                log("answer: \(text) | \(laneSummary)")
                commitTurn()
                submittedForCurrent = false
                PhoneAgent.shared.answer(text)
            }
            return
        }
        if let appName = earlyMatchedName, isPureOpenCommand(text, appName: appName) {
            submittedForCurrent = true
            log("early open only: \(text) | \(laneSummary)")
            caption = "Opened \(earlyAppName ?? appName)."
            commitTurn()
            return
        }
        // A single-word fragment is almost always the recognizer cutting the owner
        // off ("On", "iPhone", "TLC"). Accept a known app name, "home", or a greeting;
        // drop the rest instead of sending it to the model as a task.
        let words = normalized(text).split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        if words.count == 1 {
            let word = words[0]
            buildIndexIfNeeded()
            if word == "home" || word == "الرئيسية" || word == "هوم" {
                text = "Go home"
            } else if let bundle = appIndex[word] {
                submittedForCurrent = true
                log("single app open: \(text) | \(laneSummary)")
                caption = "Opened \(text)."
                commitTurn()
                submittedForCurrent = false
                Task { try? DeviceSession.shared.agentLaunch(bundleID: bundle) }
                return
            } else if !["hello", "hi", "hey", "thanks", "thank", "yes", "no", "مرحبا", "أهلا", "اهلا", "شكرا", "نعم", "لا"].contains(word) {
                log("ignored short prompt: \(text)")
                commitTurn()
                return
            }
        }
        submittedForCurrent = true
        log("prompt: \(text) | \(laneSummary)")
        commitTurn()
        submittedForCurrent = false
        PhoneAgent.shared.run(prompt: text, continuing: voiceRunID)
        voiceRunID = PhoneAgent.shared.liveRun?.id
    }

    private func clearTurn() {
        prefixText = ""
        latestPartial = ""
        transcript = ""
        lastObservedText = ""
        lastChange = nil
        submittedForCurrent = false
        bargeQueued = false
        turnBaseWords = 0
        earlyBundle = nil
        earlyAppName = nil
        earlyMatchedName = nil
    }

    /// Ends the current utterance without cancelling the live recognition tasks.
    /// The next words spoken are measured from the current word count, so listening
    /// stays instant between prompts and while the agent is still finishing.
    private func commitTurn() {
        turnBaseWords = latestPartial.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" }).count
        prefixText = ""
        transcript = ""
        lastObservedText = ""
        lastChange = nil
        submittedForCurrent = false
        bargeQueued = false
        earlyBundle = nil
        earlyAppName = nil
        earlyMatchedName = nil
    }

    // MARK: Stop / barge-in

    /// Returns true when the text is a stop command and was handled.
    private func checkStop(_ text: String) -> Bool {
        let words = normalized(text)
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
        guard !words.isEmpty else { return false }
        let isStop = words.contains { Self.stopWords.contains($0) }
        guard isStop else { return false }

        let agentRunning = PhoneAgent.shared.isRunning
        if agentRunning {
            suppressNextOutcomeSpeech = true
            submittedForCurrent = true
            commitTurn()
            log("stop command")
            PhoneAgent.shared.stop()
            return true
        }
        if isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
            submittedForCurrent = true
            commitTurn()
            return true
        }
        return false
    }

    // MARK: Text status (TTS intentionally off; the mic must stay live)

    private func speak(_ text: String) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, isOn else { return }
        caption = clean
        log("caption: \(clean)")
    }

    private func speechFinished(_ text: String) {
        guard text == currentSpeechText else { return }
        isSpeaking = false
        currentSpeechText = ""
        lastSpokenQuestion = nil
        if isOn {
            resetRecognition(keepPrefix: false)
        }
    }

    private func languageCode(for text: String) -> String {
        if text.unicodeScalars.contains(where: { (0x0600...0x06FF).contains($0.value) || (0x0750...0x077F).contains($0.value) }) {
            return "ar-SA"
        }
        return locale
    }

    private func questionChanged(_ question: String) {
        guard isOn, question != lastSpokenQuestion else { return }
        lastSpokenQuestion = question
        commitTurn()
        caption = question
        log("question: \(question)")
    }

    private func runningChanged(_ running: Bool) {
        let was = wasRunning
        wasRunning = running
        guard isOn else { return }
        if running && !was {
            log("agent started")
            return
        }
        if !running && was {
            let outcome = PhoneAgent.shared.history.first?.outcome ?? ""
            lastSpokenQuestion = nil
            log("agent ended: \(outcome)")
            let clean: String
            if outcome.hasPrefix("done: ") { clean = String(outcome.dropFirst(6)) }
            else if outcome.hasPrefix("error: ") { clean = "Error: \(outcome.dropFirst(7))" }
            else if outcome == "stopped" { clean = "Stopped." }
            else { clean = outcome }
            if !clean.isEmpty {
                caption = clean
                log("caption: \(clean)")
            }
            // Keep the live recognition tasks running so the next command is heard
            // immediately instead of waiting for a fresh recognizer to warm up.
        }
    }

    // MARK: Early app opening

    private func normalized(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .replacingOccurrences(of: "ـ", with: "")
    }

    private func checkEarlyOpen(_ text: String) {
        guard !isSpeaking, !PhoneAgent.shared.isRunning, earlyBundle == nil else { return }
        let lower = normalized(text)
        let prefixes = ["open ", "launch ", "start ", "افتح ", "فتح ", "شغل ", "شغّل "]
        guard let prefix = prefixes.first(where: { lower.hasPrefix($0) }) else { return }
        var remainder = String(lower.dropFirst(prefix.count))
        for filler in ["the ", "app ", "تطبيق ", "برنامج "] where remainder.hasPrefix(filler) {
            remainder.removeFirst(filler.count)
        }
        let words = remainder.split(separator: " ").map(String.init)
        guard !words.isEmpty else { return }
        buildIndexIfNeeded()
        for count in stride(from: min(4, words.count), through: 1, by: -1) {
            let name = words.prefix(count).joined(separator: " ")
                .trimmingCharacters(in: CharacterSet(charactersIn: ".,،!?؟"))
            if let bundle = appIndex[name] {
                earlyBundle = bundle
                earlyAppName = name
                earlyMatchedName = name
                log("early open \(name) -> \(bundle)")
                Task { try? DeviceSession.shared.agentLaunch(bundleID: bundle) }
                return
            }
        }
    }

    private func isPureOpenCommand(_ text: String, appName: String) -> Bool {
        let lower = normalized(text)
        let prefixes = ["open ", "launch ", "start ", "افتح ", "فتح ", "شغل ", "شغّل "]
        guard let prefix = prefixes.first(where: { lower.hasPrefix($0) }) else { return false }
        var remainder = String(lower.dropFirst(prefix.count))
        for filler in ["the ", "app ", "تطبيق ", "برنامج "] where remainder.hasPrefix(filler) {
            remainder.removeFirst(filler.count)
        }
        remainder = remainder.trimmingCharacters(in: CharacterSet(charactersIn: " .,!?،؟"))
        return remainder == appName
    }

    private func refreshApps() {
        guard Connection.shared.isReady else { return }
        if let apps = try? DeviceSession.shared.getAllApps(), !apps.isEmpty {
            appIndex = [:]
            indexBuilt = true
            for (bundle, name) in apps {
                let key = normalized(name)
                if !key.isEmpty { appIndex[key] = bundle }
                appIndex[normalized(bundle)] = bundle
            }
            for entry in Self.builtinApps {
                for name in entry.names {
                    let key = normalized(name)
                    if appIndex[key] == nil { appIndex[key] = entry.bundle }
                }
            }
        } else {
            buildIndexIfNeeded()
        }
    }

    private func buildIndexIfNeeded() {
        guard !indexBuilt else { return }
        indexBuilt = true
        for entry in Self.builtinApps {
            for name in entry.names {
                appIndex[normalized(name)] = entry.bundle
            }
        }
        if Connection.shared.isReady, let apps = try? DeviceSession.shared.getAllApps() {
            for (bundle, name) in apps {
                appIndex[normalized(name)] = bundle
            }
        }
    }

    // MARK: Logging

    private func log(_ line: String) {
        let stamped = "\(ISO8601DateFormatter().string(from: Date())) \(line)\n"
        let url = URL.documentsDirectory.appending(path: "handsfree.log")
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(Data(stamped.utf8))
            try? handle.close()
        } else {
            try? Data(stamped.utf8).write(to: url)
        }
    }
}

// MARK: - UI

struct HandsFreeBar: View {
    @ObservedObject var handsFree: HandsFree
    @ObservedObject var agent: PhoneAgent

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                LiveVoiceOrb(meter: handsFree.meter, live: handsFree.isOn)
                    .frame(width: 42, height: 42)
                Text(status).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Text("EN · ع").font(.caption2.monospaced()).foregroundStyle(.tertiary)
            }
            if !handsFree.transcript.isEmpty {
                Text(handsFree.transcript)
                    .font(.footnote)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .lineLimit(3)
            }
            if !handsFree.caption.isEmpty {
                Text(handsFree.caption)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .lineLimit(3)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .padding(.horizontal, 12)
    }

    private var status: String {
        if let error = handsFree.error { return error }
        if agent.isRunning && agent.question != nil { return "Waiting for your answer…" }
        if agent.isRunning { return "Working…" }
        if handsFree.isSpeaking { return "Speaking" }
        return "Listening"
    }
}

// MARK: - Siri / Shortcuts

struct StartHandsFreeIntent: AppIntent {
    static let title: LocalizedStringResource = "Talk Hands-Free"
    static let description = IntentDescription("Start an open-mic conversation with the agent.")
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        await HandsFree.shared.start()
        return .result()
    }
}

struct StopHandsFreeIntent: AppIntent {
    static let title: LocalizedStringResource = "Stop Hands-Free"
    static let description = IntentDescription("Stop the hands-free voice conversation.")

    @MainActor
    func perform() async throws -> some IntentResult {
        HandsFree.shared.stop()
        return .result()
    }
}
