//
//  HandsFree.swift
//  iPhoneUse
//
//  Open-mic voice mode using Apple's on-device speech recognition.
//  iOS's on-device SFSpeechRecognizer XPC service only allows ONE active
//  SFSpeechRecognitionTask per process at a time — running two concurrent tasks
//  causes an immediate mutual-cancel loop (code 203). To support automatic
//  English + Arabic without contention, we run a single live recognizer and
//  ring-buffer the current utterance's PCM frames; if Auto mode sees weak or
//  empty recognition after real voice energy, we cancel the live task first,
//  run a fast sequential one-shot recognition on the other language, and flip
//  `activeLocale` to whichever language won.
//

import AudioToolbox
import AVFoundation
import AppIntents
import Combine
import Foundation
import Speech
import SwiftUI

/// Thread-safe holder for the SINGLE active recognition request + a rolling PCM
/// ring buffer of recent audio (for sequential alternate-language fallback).
final class SpeechRequestBox: @unchecked Sendable {
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var recordFallback = true
    private var ring: [AVAudioPCMBuffer] = []
    private var ringFrames: AVAudioFrameCount = 0
    private let maxFrames: AVAudioFrameCount = 48_000 * 10 // ~10s cap (<2 MB)

    func set(_ request: SFSpeechAudioBufferRecognitionRequest?) {
        lock.lock()
        self.request = request
        lock.unlock()
    }

    func setRecordForFallback(_ enabled: Bool) {
        lock.lock()
        recordFallback = enabled
        if !enabled {
            ring.removeAll(keepingCapacity: true)
            ringFrames = 0
        }
        lock.unlock()
    }

    func clearBuffer() {
        lock.lock()
        ring.removeAll(keepingCapacity: true)
        ringFrames = 0
        lock.unlock()
    }

    func snapshotBuffer() -> [AVAudioPCMBuffer] {
        lock.lock()
        defer { lock.unlock() }
        return ring
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        let active = request
        let shouldRecord = recordFallback
        lock.unlock()
        if shouldRecord, let copy = Self.clone(buffer) {
            lock.lock()
            ring.append(copy)
            ringFrames += copy.frameLength
            while ringFrames > maxFrames, !ring.isEmpty {
                let dropped = ring.removeFirst()
                ringFrames = ringFrames >= dropped.frameLength ? ringFrames - dropped.frameLength : 0
            }
            lock.unlock()
        }
        active?.append(buffer)
    }

    private static func clone(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard buffer.frameLength > 0,
              let out = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else {
            return nil
        }
        out.frameLength = buffer.frameLength
        let channels = Int(buffer.format.channelCount)
        let bytesPerFrame = Int(buffer.format.streamDescription.pointee.mBytesPerFrame)
        let byteCount = Int(buffer.frameLength) * bytesPerFrame
        if let src = buffer.floatChannelData, let dst = out.floatChannelData {
            for ch in 0..<channels {
                memcpy(dst[ch], src[ch], byteCount)
            }
            return out
        }
        if let src = buffer.int16ChannelData, let dst = out.int16ChannelData {
            for ch in 0..<channels {
                memcpy(dst[ch], src[ch], byteCount)
            }
            return out
        }
        return nil
    }
}

final class InputLevelBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Float = 0
    private var peak: Float = 0
    private var lastVoice: Date?

    func update(_ value: Float, voiceThreshold: Float = 0.14) {
        lock.lock()
        self.value = value
        if value > self.peak { self.peak = value }
        if value >= voiceThreshold { self.lastVoice = Date() }
        lock.unlock()
    }

    func get() -> Float {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func snapshot() -> (current: Float, peak: Float, lastVoice: Date?) {
        lock.lock()
        defer { lock.unlock() }
        return (value, peak, lastVoice)
    }

    func resetPeak() {
        lock.lock()
        peak = 0
        lastVoice = nil
        lock.unlock()
    }
}

private final class OnceResume<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private var continuation: CheckedContinuation<T, Never>?

    init(_ continuation: CheckedContinuation<T, Never>) {
        self.continuation = continuation
    }

    func resume(_ value: T) {
        lock.lock()
        guard !done, let cont = continuation else {
            lock.unlock()
            return
        }
        done = true
        continuation = nil
        lock.unlock()
        cont.resume(returning: value)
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

    static let localeChoices = ["auto", "en-US", "ar-SA"]
    static let autoLanguageLabel = "Auto (EN + AR)"

    @Published var locale: String {
        didSet {
            guard locale != oldValue else { return }
            UserDefaults.standard.set(locale, forKey: "handsFreeLocale")
            requestBox.setRecordForFallback(locale == "auto")
            if locale != "auto" {
                activeLocale = locale
            }
            if isOn {
                resetRecognition(keepPrefix: false)
            }
        }
    }
    @Published private(set) var activeLocale: String = "en-US"
    @Published private(set) var isOn = false
    @Published private(set) var isSpeaking = false
    @Published private(set) var transcript = ""
    @Published private(set) var caption = ""
    @Published private(set) var error: String?
    let meter = LevelMeter()

    /// Only ONE SFSpeechRecognitionTask runs at a time (iOS on-device speech XPC
    /// rejects concurrent tasks with code 203). Both recognizers are kept ready
    /// for sequential auto-fallback.
    private var enRecognizer: SFSpeechRecognizer?
    private var arRecognizer: SFSpeechRecognizer?
    private var engine = AVAudioEngine()
    private let synthesizer = AVSpeechSynthesizer()
    private let speechDelegate = SpeechDelegate()
    private let requestBox = SpeechRequestBox()
    private let levelBox = InputLevelBox()

    private var activeRequest: SFSpeechAudioBufferRecognitionRequest?
    private var activeTask: SFSpeechRecognitionTask?
    private var activeText = ""
    private var activeConfidence = 0.0
    private var taskAlive = false
    private var laneRun = 0
    private var silentErrorCount = 0
    private var isCheckingAlternate = false
    private var lastFallbackCheckAt = Date.distantPast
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
    private var lastPromptDispatchedAt = Date.distantPast
    /// One chat for this hands-free session; follow-up utterances continue it.
    private var voiceRunID: UUID?
    private var cancellables = Set<AnyCancellable>()

    private var appIndex: [String: String] = [:] // normalized name -> bundle id
    private var indexBuilt = false

    /// Apps we can open before the model answers, in English and Arabic.
    private static let builtinApps: [(bundle: String, names: [String])] = [
        ("com.apple.facetime", ["FaceTime", "فيس تايم", "فيستايم"]),
        ("com.google.gemini", ["Gemini", "جيمناي", "جيميني", "جيمني"]),
        ("com.openai.chat", ["ChatGPT", "شات جي بي تي", "تشات جي بي تي"]),
        ("com.google.Maps", ["Google Maps", "قوقل ماب", "خرائط قوقل", "خرائط جوجل"]),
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

    private static let negationWords: Set<String> = [
        "لا", "ما", "مش", "مو", "dont", "don't", "not", "never",
    ]

    private init() {
        let saved = UserDefaults.standard.string(forKey: "handsFreeLocale") ?? "auto"
        locale = Self.localeChoices.contains(saved) ? saved : "auto"
        activeLocale = (locale == "ar-SA") ? "ar-SA" : "en-US"
        requestBox.setRecordForFallback(locale == "auto")
        enRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
        arRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "ar-SA"))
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

    var localeBadge: String {
        switch locale {
        case "auto": return activeLocale == "ar-SA" ? "AUTO · ع" : "AUTO · EN"
        case "ar-SA": return "ع"
        default: return "EN"
        }
    }

    func cycleLocale() {
        switch locale {
        case "auto": locale = "en-US"
        case "en-US": locale = "ar-SA"
        default: locale = "auto"
        }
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
        enRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
        arRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "ar-SA"))
        guard (enRecognizer?.isAvailable ?? false) || (arRecognizer?.isAvailable ?? false) else {
            error = "Speech recognition isn't available right now. Check that Siri & Dictation are on."
            return
        }

        if locale != "auto" {
            activeLocale = locale
        } else if activeLocale == "en-US", !(enRecognizer?.isAvailable ?? false), (arRecognizer?.isAvailable ?? false) {
            activeLocale = "ar-SA"
        } else if activeLocale == "ar-SA", !(arRecognizer?.isAvailable ?? false), (enRecognizer?.isAvailable ?? false) {
            activeLocale = "en-US"
        }

        BackgroundAudioManager.shared.suspended = true
        sessionInterrupted = false
        silentErrorCount = 0
        isCheckingAlternate = false
        levelBox.resetPeak()
        requestBox.clearBuffer()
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
        let inputs = AVAudioSession.sharedInstance().currentRoute.inputs.map(\.portName).joined(separator: ",")
        log("started mode=\(locale) active=\(activeLocale) inputs=[\(inputs)] en=\(enRecognizer?.isAvailable ?? false)/onDevice=\(enRecognizer?.supportsOnDeviceRecognition ?? false) ar=\(arRecognizer?.isAvailable ?? false)/onDevice=\(arRecognizer?.supportsOnDeviceRecognition ?? false)")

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
        isCheckingAlternate = false
        currentSpeechText = ""
        synthesizer.stopSpeaking(at: .immediate)
        silenceTimer?.invalidate()
        silenceTimer = nil
        rollTimer?.invalidate()
        rollTimer = nil
        generation += 1
        laneRun += 1
        stopActiveTask()
        requestBox.clearBuffer()
        levelBox.resetPeak()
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
                if let level = Self.level(of: buffer) { levelBox.update(level) }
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
            let inputs = AVAudioSession.sharedInstance().currentRoute.inputs.map(\.portName).joined(separator: ",")
            self.log("route change: \(String(describing: reason)) inputs=[\(inputs)]")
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

    /// Rebuild the audio engine and active recognition task after an interruption,
    /// route change, or media reset.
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
        enRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
        arRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "ar-SA"))
        do {
            try configureSession()
            resetRecognition(keepPrefix: false)
            try startEngine()
            log("audio restarted")
        } catch {
            log("audio restart failed: \(error.localizedDescription)")
        }
    }

    // MARK: Recognition (single active task)

    private func recognizer(for localeID: String) -> SFSpeechRecognizer? {
        localeID == "ar-SA" ? arRecognizer : enRecognizer
    }

    private func alternateLocale(of localeID: String) -> String {
        localeID == "ar-SA" ? "en-US" : "ar-SA"
    }

    private func stopActiveTask() {
        requestBox.set(nil)
        activeRequest?.endAudio()
        activeRequest = nil
        activeTask?.cancel()
        activeTask = nil
        taskAlive = false
    }

    private func resetRecognition(keepPrefix: Bool) {
        generation += 1
        let currentGeneration = generation
        laneRun += 1
        stopActiveTask()
        restartScheduled = false
        if keepPrefix {
            prefixText += latestPartial
        } else {
            prefixText = ""
            requestBox.clearBuffer()
            levelBox.resetPeak()
        }
        latestPartial = ""
        transcript = prefixText
        lastObservedText = transcript
        lastChange = nil
        submittedForCurrent = false
        activeText = ""
        activeConfidence = 0
        turnBaseWords = 0

        guard isOn else { return }
        startSingleTask(localeID: activeLocale, generation: currentGeneration)
        if !taskAlive {
            scheduleRestart(after: 1.0)
        }
    }

    private func startSingleTask(localeID: String, generation currentGeneration: Int) {
        guard let rec = recognizer(for: localeID), rec.isAvailable else {
            taskAlive = false
            log("recognizer unavailable for \(localeID)")
            return
        }
        laneRun += 1
        let currentRun = laneRun
        stopActiveTask()
        activeText = ""
        activeConfidence = 0

        let request = makeRequest(for: rec)
        activeRequest = request
        requestBox.set(request)
        taskAlive = true

        activeTask = rec.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor [weak self] in
                guard let self, self.isOn,
                      self.generation == currentGeneration,
                      self.laneRun == currentRun else { return }
                self.handle(result: result, error: error)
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

    private func handle(result: SFSpeechRecognitionResult?, error: Error?) {
        if let result {
            let transcription = result.bestTranscription
            let text = transcription.formattedString
            activeText = text
            activeConfidence = Self.averageConfidence(transcription)
            latestPartial = text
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
                taskAlive = false
                scheduleRestart(after: 0.15)
            }
        }
        if let error, isOn, !isCheckingAlternate {
            taskAlive = false
            let code = (error as NSError).code
            let silent = code == 203 || error.localizedDescription.localizedCaseInsensitiveContains("no speech")
            if silent {
                silentErrorCount += 1
                if silentErrorCount == 1 || silentErrorCount % 10 == 0 {
                    log("speech silence reset (\(activeLocale), code \(code), count=\(silentErrorCount))")
                }
            } else {
                log("speech error \(activeLocale) (code \(code)): \(error.localizedDescription)")
            }
            scheduleRestart(after: silent ? 0.25 : 0.8)
        }
    }

    /// Runs a one-shot sequential offline recognition on buffered PCM frames.
    /// Caller MUST have stopped the active live task first so only one task exists.
    private func recognizeOffline(buffers: [AVAudioPCMBuffer], localeID: String) async -> (text: String, confidence: Double) {
        guard !buffers.isEmpty, let rec = recognizer(for: localeID), rec.isAvailable else {
            return ("", 0)
        }
        let request = makeRequest(for: rec)
        request.shouldReportPartialResults = false
        for buf in buffers {
            request.append(buf)
        }
        request.endAudio()

        return await withCheckedContinuation { continuation in
            let once = OnceResume<(text: String, confidence: Double)>(continuation)
            let task = rec.recognitionTask(with: request) { result, error in
                if let result, result.isFinal {
                    let tr = result.bestTranscription
                    once.resume((tr.formattedString.trimmingCharacters(in: .whitespacesAndNewlines),
                                 Self.averageConfidence(tr)))
                } else if error != nil {
                    once.resume(("", 0))
                }
            }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(2500))
                task.cancel()
                once.resume(("", 0))
            }
        }
    }

    private func tryAlternateLanguage(primaryText: String, primaryConfidence: Double,
                                      forSteer: Bool) {
        guard isOn, locale == "auto", !isCheckingAlternate else { return }
        let buffers = requestBox.snapshotBuffer()
        guard !buffers.isEmpty else { return }

        let primaryLocale = activeLocale
        let otherLocale = alternateLocale(of: primaryLocale)
        guard recognizer(for: otherLocale)?.isAvailable == true else { return }

        isCheckingAlternate = true
        lastFallbackCheckAt = Date()
        generation += 1
        laneRun += 1
        stopActiveTask()
        requestBox.clearBuffer()
        levelBox.resetPeak()

        Task { @MainActor [weak self] in
            guard let self else { return }
            let finalPrimary: (text: String, confidence: Double)
            let primaryMatchesScript = (primaryLocale == "ar-SA") ? Self.containsArabic(primaryText) : !Self.containsArabic(primaryText)
            if !primaryText.isEmpty && primaryConfidence < 0.01 {
                let verified = await self.recognizeOffline(buffers: buffers, localeID: primaryLocale)
                let verifiedMatches = (primaryLocale == "ar-SA") ? Self.containsArabic(verified.text) : !Self.containsArabic(verified.text)
                if !verified.text.isEmpty && verifiedMatches && verified.confidence >= 0.92 {
                    self.isCheckingAlternate = false
                    guard self.isOn else { return }
                    self.resetRecognition(keepPrefix: false)
                    if forSteer {
                        self.dispatchSteer(verified.text)
                    } else {
                        self.dispatchFinalTurn(verified.text)
                    }
                    return
                }
                finalPrimary = verified.text.isEmpty ? (primaryText, primaryConfidence) : verified
            } else {
                finalPrimary = (primaryText, primaryConfidence)
            }

            let alt = await self.recognizeOffline(buffers: buffers, localeID: otherLocale)
            self.isCheckingAlternate = false
            guard self.isOn else { return }

            let chosenText: String
            let altMatchesScript = (otherLocale == "ar-SA") ? Self.containsArabic(alt.text) : !Self.containsArabic(alt.text)
            let finalPrimaryMatches = !finalPrimary.text.isEmpty && ((primaryLocale == "ar-SA") ? Self.containsArabic(finalPrimary.text) : !Self.containsArabic(finalPrimary.text))
            let altIsShortcut = self.isKnownShortcut(alt.text)
            let primaryIsShortcut = self.isKnownShortcut(finalPrimary.text)
            let altWords = self.normalized(alt.text).split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            let enoughForSwitch = altWords.count >= 2 || altIsShortcut
            let minAltConf = forSteer ? 0.72 : 0.50
            if enoughForSwitch && !alt.text.isEmpty && altMatchesScript && alt.confidence >= minAltConf
                && (finalPrimary.text.isEmpty
                    || !finalPrimaryMatches
                    || alt.confidence > finalPrimary.confidence + 0.06
                    || (altIsShortcut && !primaryIsShortcut && alt.confidence >= 0.65)) {
                self.activeLocale = otherLocale
                chosenText = alt.text
                self.log("auto-switched \(primaryLocale) -> \(otherLocale) (alt \(String(format: "%.2f", alt.confidence)) \"\(alt.text.prefix(60))\" vs primary \(String(format: "%.2f", finalPrimary.confidence)) \"\(finalPrimary.text.prefix(60))\")")
            } else {
                _ = primaryMatchesScript
                self.log("auto-check kept \(primaryLocale) (primary \(String(format: "%.2f", finalPrimary.confidence)) \"\(finalPrimary.text.prefix(50))\" vs alt \(String(format: "%.2f", alt.confidence)) \"\(alt.text.prefix(50))\")")
                chosenText = finalPrimary.text.isEmpty ? primaryText : finalPrimary.text
            }

            self.resetRecognition(keepPrefix: false)
            if !chosenText.isEmpty {
                if forSteer {
                    self.dispatchSteer(chosenText)
                } else {
                    self.dispatchFinalTurn(chosenText)
                }
            }
        }
    }

    private func languageScore(text: String, confidence: Double, localeID: String) -> Double {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return 0 }
        let hasArabic = Self.containsArabic(clean)
        let matchesScript = (localeID == "ar-SA") ? hasArabic : !hasArabic
        let words = clean.split(separator: " ").count
        return confidence + (matchesScript ? 0.12 : 0.0) + min(0.06, Double(words) * 0.01)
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

    private var laneSummary: String {
        let t = activeText.trimmingCharacters(in: .whitespacesAndNewlines)
        return "lang=\(activeLocale) conf=\(String(format: "%.2f", activeConfidence)) \"\(t.prefix(80))\""
    }

    private func scheduleRestart(after delay: Double) {
        guard isOn, !restartScheduled, !isCheckingAlternate else { return }
        restartScheduled = true
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(delay * 1000)))
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.restartScheduled = false
                guard self.isOn, !self.isCheckingAlternate else { return }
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

    /// True when the active recognizer's transcript is empty, wrong-script, or unverified low-confidence.
    private func needsAlternateCheck(for text: String) -> Bool {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return true }
        if earlyMatchedName != nil || matchDirectVoiceCommand(clean) != nil { return false }
        let hasArabic = Self.containsArabic(clean)
        if activeLocale == "ar-SA" {
            if !hasArabic { return true }
        } else {
            if hasArabic { return true }
        }
        return activeConfidence < 0.65
    }

    private func tick() {
        guard isOn else { return }
        let snap = levelBox.snapshot()
        meter.levels = (meter.levels + [snap.current]).suffix(VoiceRecorder.levelCount)

        if !engine.isRunning {
            let retryInterval = sessionInterrupted ? 15.0 : 1.2
            if Date().timeIntervalSince(lastAudioRestart) > retryInterval {
                restartAudio(reason: sessionInterrupted ? "interruption held" : "engine stopped")
            }
        }
        if Date().timeIntervalSince(lastHeartbeat) > 5 {
            lastHeartbeat = Date()
            log("alive engine=\(engine.isRunning) interrupted=\(sessionInterrupted) mode=\(locale) lang=\(activeLocale) task=\(taskAlive) conf=\(String(format: "%.2f", activeConfidence)) lvl=\(String(format: "%.2f", snap.current)) peak=\(String(format: "%.2f", snap.peak))")
        }

        if isCheckingAlternate { return }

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

        // In Auto mode, if real voice energy occurred and then went quiet for 0.9s
        // while the active recognizer heard nothing, check the other language offline.
        if text.isEmpty, locale == "auto", !isSpeaking,
           snap.peak >= 0.14, let lastVoice = snap.lastVoice {
            let quietAfterVoice = Date().timeIntervalSince(lastVoice)
            if quietAfterVoice >= 0.9, quietAfterVoice < 4.0,
               Date().timeIntervalSince(lastFallbackCheckAt) > 2.5 {
                let isSteer = PhoneAgent.shared.isRunning && PhoneAgent.shared.question == nil
                if isSteer && Date().timeIntervalSince(lastPromptDispatchedAt) <= 1.8 {
                    return
                }
                tryAlternateLanguage(primaryText: "", primaryConfidence: 0, forSteer: isSteer)
            }
            return
        }

        guard !text.isEmpty, let lastChange else { return }
        let quiet = Date().timeIntervalSince(lastChange)

        if PhoneAgent.shared.isRunning && PhoneAgent.shared.question == nil && !isSpeaking {
            if quiet > 0.5, !bargeQueued {
                bargeQueued = true
                if locale == "auto", needsAlternateCheck(for: text),
                   Date().timeIntervalSince(lastFallbackCheckAt) > 2.5 {
                    tryAlternateLanguage(primaryText: text, primaryConfidence: activeConfidence, forSteer: true)
                    return
                }
                dispatchSteer(text)
            }
            return
        }
        if isSpeaking { return }

        let threshold = PhoneAgent.shared.question != nil ? 0.55 : 0.75
        if quiet > threshold {
            finishTurnIfPossible(force: false)
        }
    }

    private func dispatchSteer(_ text: String) {
        let words = normalized(text).split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        let singleWordCommand = words.count == 1 && ["home", "back", "الرئيسية", "رجوع", "هوم", "بيت"].contains(String(words[0]))
        if words.count < 2 && !singleWordCommand {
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

    private func rollRecognition() {
        guard isOn, !isCheckingAlternate else { return }
        if PhoneAgent.shared.isRunning && PhoneAgent.shared.question == nil {
            resetRecognition(keepPrefix: false)
        } else if !isSpeaking {
            resetRecognition(keepPrefix: true)
        }
    }

    private func finishTurnIfPossible(force: Bool) {
        guard isOn, !submittedForCurrent, !isSpeaking, !isCheckingAlternate else { return }
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }

        if !force, locale == "auto", needsAlternateCheck(for: text),
           Date().timeIntervalSince(lastFallbackCheckAt) > 2.5 {
            tryAlternateLanguage(primaryText: text, primaryConfidence: activeConfidence, forSteer: false)
            return
        }
        dispatchFinalTurn(text)
    }

    private func dispatchFinalTurn(_ rawText: String) {
        guard isOn, !submittedForCurrent, !isSpeaking else { return }
        var text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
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
            resetRecognition(keepPrefix: false)
            return
        }
        if let open = matchPureOpenCommand(text) {
            submittedForCurrent = true
            log("direct open: \(open.name) -> \(open.bundle) (\(text)) | \(laneSummary)")
            caption = "Opened \(open.name)."
            resetRecognition(keepPrefix: false)
            Task {
                if !Connection.shared.isReady {
                    await Connection.shared.connect()
                }
                try? DeviceSession.shared.agentLaunch(bundleID: open.bundle)
                AudioServicesPlaySystemSound(1519)
            }
            return
        }
        if isStopSessionCommand(text) {
            log("stop session voice command: \(text)")
            caption = "Stopped."
            stop()
            return
        }
        if let cmd = matchDirectVoiceCommand(text) {
            submittedForCurrent = true
            log("direct: \(cmd.label) (\(text)) | \(laneSummary)")
            caption = cmd.label
            resetRecognition(keepPrefix: false)
            Task {
                if !Connection.shared.isReady {
                    await Connection.shared.connect()
                }
                try? cmd.action()
                AudioServicesPlaySystemSound(1519)
            }
            return
        }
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
                resetRecognition(keepPrefix: false)
                Task { try? DeviceSession.shared.agentLaunch(bundleID: bundle) }
                return
            } else {
                log("ignored short prompt: \(text)")
                commitTurn()
                return
            }
        }
        submittedForCurrent = true
        lastPromptDispatchedAt = Date()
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

    /// Ends the current utterance without cancelling the live recognition task.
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
        requestBox.clearBuffer()
        levelBox.resetPeak()
    }

    // MARK: Stop / barge-in

    private func checkStop(_ text: String) -> Bool {
        let words = normalized(text)
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
        guard !words.isEmpty, words.count <= 3 else { return false }
        guard !words.contains(where: { Self.negationWords.contains($0) }) else { return false }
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
            commitTurn()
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
        }
    }

    // MARK: Early app opening

    private func isStopSessionCommand(_ rawText: String) -> Bool {
        let key = normalized(rawText).trimmingCharacters(in: CharacterSet(charactersIn: " .,!?،؟"))
        return [
            "stop session", "stop the session", "stop the station", "end session", "stop listening",
            "وقف الجلسة", "اقفل الجلسة", "قفل المايك", "خلاص وقف", "خلاص stop the session", "خلاص stop the station",
        ].contains(key)
    }

    private func isKnownShortcut(_ text: String) -> Bool {
        isStopSessionCommand(text) || matchDirectVoiceCommand(text) != nil || matchPureOpenCommand(text) != nil
    }

    private func matchPureOpenCommand(_ rawText: String) -> (name: String, bundle: String)? {
        let lower = normalized(rawText)
        let prefixes = ["open ", "launch ", "start ", "افتح ", "فتح ", "شغل ", "شغّل "]
        guard let prefix = prefixes.first(where: { lower.hasPrefix($0) }) else { return nil }
        var remainder = String(lower.dropFirst(prefix.count))
        for filler in ["the ", "app ", "تطبيق ", "برنامج "] where remainder.hasPrefix(filler) {
            remainder.removeFirst(filler.count)
        }
        remainder = remainder.trimmingCharacters(in: CharacterSet(charactersIn: " .,!?،؟"))
        guard !remainder.isEmpty else { return nil }
        buildIndexIfNeeded()
        guard let bundle = appIndex[remainder] else { return nil }
        return (remainder, bundle)
    }

    private func matchDirectVoiceCommand(_ rawText: String) -> (label: String, action: @Sendable () throws -> Void)? {
        let key = normalized(rawText).trimmingCharacters(in: CharacterSet(charactersIn: " .,!?،؟"))
        switch key {
        case "home", "go home", "home screen", "go to home", "go to home screen",
             "close app", "close this app", "اقفل التطبيق", "سكر التطبيق",
             "الرئيسية", "الشاشة الرئيسية", "هوم", "روح الرئيسية", "ارجع الرئيسية":
            return ("Home.", { try DeviceSession.shared.agentHome() })
        case "back", "go back", "رجوع", "ارجع", "ارجع ورا":
            return ("Back.", { try DeviceSession.shared.agentBack() })
        case "scroll down", "swipe up", "page down",
             "انزل", "انزل تحت", "اسحب لتحت", "انزل اسفل", "انزل أسفل":
            return ("Scrolled down.", { try DeviceSession.shared.agentScroll(direction: "down", amount: "medium") })
        case "scroll up", "swipe down", "page up",
             "اطلع", "اطلع فوق", "اسحب لفوق", "اصعد":
            return ("Scrolled up.", { try DeviceSession.shared.agentScroll(direction: "up", amount: "medium") })
        case "scroll left", "swipe right", "يسار", "اسحب يسار", "روح يسار":
            return ("Scrolled left.", { try DeviceSession.shared.agentScroll(direction: "left", amount: "medium") })
        case "scroll right", "swipe left", "يمين", "اسحب يمين", "روح يمين":
            return ("Scrolled right.", { try DeviceSession.shared.agentScroll(direction: "right", amount: "medium") })
        case "volume up", "turn up the volume", "turn volume up",
             "ارفع الصوت", "علي الصوت", "زود الصوت":
            return ("Volume up.", { try DeviceSession.shared.agentButton(page: 0x0C, code: 0xE9, holdMs: 80) })
        case "volume down", "turn down the volume", "turn volume down",
             "وطي الصوت", "نزل الصوت", "خفض الصوت":
            return ("Volume down.", { try DeviceSession.shared.agentButton(page: 0x0C, code: 0xEA, holdMs: 80) })
        default:
            return nil
        }
    }

    private func normalized(_ text: String) -> String {
        let strippedScalars = text.unicodeScalars.filter { scalar in
            switch scalar.value {
            case 0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069, 0xFEFF:
                return false
            default:
                return true
            }
        }
        return String(String.UnicodeScalarView(strippedScalars))
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .replacingOccurrences(of: "ـ", with: "")
            .replacingOccurrences(of: "أ", with: "ا")
            .replacingOccurrences(of: "إ", with: "ا")
            .replacingOccurrences(of: "آ", with: "ا")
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
            for (bundle, name) in apps where !Decide.isHelperBundle(bundle) {
                let key = normalized(name)
                if !key.isEmpty && appIndex[key] == nil { appIndex[key] = bundle }
                appIndex[normalized(bundle)] = bundle
            }
            for entry in Self.builtinApps {
                for name in entry.names {
                    let key = normalized(name)
                    appIndex[key] = entry.bundle
                }
            }
        } else {
            buildIndexIfNeeded()
        }
    }

    private func buildIndexIfNeeded() {
        guard !indexBuilt else { return }
        indexBuilt = true
        if Connection.shared.isReady, let apps = try? DeviceSession.shared.getAllApps() {
            for (bundle, name) in apps where !Decide.isHelperBundle(bundle) {
                let key = normalized(name)
                if !key.isEmpty && appIndex[key] == nil { appIndex[key] = bundle }
            }
        }
        for entry in Self.builtinApps {
            for name in entry.names {
                appIndex[normalized(name)] = entry.bundle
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
                    .frame(width: 34, height: 34)
                Text(status).font(.caption.weight(.medium)).foregroundStyle(Color(red: 0.09, green: 0.16, blue: 0.26).opacity(0.75))
                Spacer()
                Button {
                    handsFree.cycleLocale()
                } label: {
                    Text(handsFree.localeBadge)
                        .font(.caption2.weight(.semibold).monospaced())
                        .foregroundStyle(Color(red: 0.09, green: 0.16, blue: 0.26))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color(red: 0.90, green: 0.94, blue: 1.0), in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Voice language \(handsFree.localeBadge)")
            }
            if !handsFree.transcript.isEmpty {
                Text(handsFree.transcript)
                    .font(.footnote)
                    .foregroundStyle(Color(red: 0.09, green: 0.16, blue: 0.26))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .lineLimit(2)
            }
            if !handsFree.caption.isEmpty {
                Text(handsFree.caption)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .lineLimit(2)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.white.opacity(0.92), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(Color(red: 0.09, green: 0.16, blue: 0.26).opacity(0.08), lineWidth: 1))
        .shadow(color: .black.opacity(0.05), radius: 8, y: 3)
        .padding(.horizontal, 12)
    }

    private var status: String {
        if let error = handsFree.error { return error }
        if agent.isRunning && agent.question != nil { return "Needs help" }
        if agent.isRunning { return "Working" }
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
