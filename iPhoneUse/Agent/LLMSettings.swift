//
//  LLMSettings.swift
//  iPhoneUse
//
//  Which OpenAI-compatible endpoint the agent talks to. Provider/model picking is
//  modeled on esp32-iphone-agent (https://github.com/onehumanbeing/esp32-iphone-agent, MIT).
//

import Foundation
import Security

enum LLMProvider: String, CaseIterable, Identifiable {
    case openRouter, custom
    var id: String { rawValue }
    var title: String { self == .openRouter ? "OpenRouter" : "Custom URL" }
}

/// What one agent run needs, read once on the main actor.
struct LLMConfig: Sendable {
    var chatURL: URL
    var apiKey: String
    var model: String
    var maxSteps: Int
    var systemPrompt: String
    /// Ask OpenRouter for the fast service tier (faster, pricier) where the model has one.
    var fastTier = false
    /// Skip model-side reasoning tokens for faster tool calls; models that refuse
    /// are retried with reasoning on and remembered in `Decide.reasoningRequired`.
    var noReasoning = true
    /// One id per run, sent as x-opencode-session to OpenCode Go.
    var sessionID = UUID().uuidString
}

@MainActor
final class LLMSettings: ObservableObject {
    static let shared = LLMSettings()
    static let openRouterURL = "https://openrouter.ai/api/v1"
    /// OpenCode Go exposes an OpenAI-compatible endpoint at this base URL.
    static let defaultCustomURL = "https://opencode.ai/inference/go/openai/v1"
    static let defaultModel = "gpt-6-luna"
    /// Bump to migrate existing installs off older defaults.
    static let defaultModelVersion = "2"
    /// Bump to push a changed default prompt into an existing install.
    static let defaultSystemPromptVersion = "7"
    /// The "Use …" buttons under the model row.
    static let quickModels = [(name: "Haiku", id: "anthropic/claude-haiku-5.5"), (name: "Sonnet", id: "anthropic/claude-sonnet-5.5")]
    /// Curated OpenCode Go models for quick testing from Settings.
    static let openCodeQuickModels: [(name: String, id: String)] = [
        ("GPT-6 Luna", "gpt-6-luna"),
        ("Qwen 3.8 Flash", "qwen3.8-flash"),
        ("Claude Haiku 5.5", "claude-haiku-5-5"),
        ("GLM 5.3", "glm-5.3"),
        ("Kimi K3", "kimi-k3"),
        ("DeepSeek V4.1 Fast", "deepseek-v4.1-flash-fast"),
        ("GLM 5.3 Flash", "glm-5.3-flash"),
    ]
    /// Fast OpenRouter transcription models, first is the default.
    static let voiceModels = [
        "openai/whisper-large-v3-turbo",
        "nvidia/parakeet-tdt-0.6b-v3",
        "openai/gpt-4o-mini-transcribe",
        "mistralai/voxtral-mini-transcribe",
        "elevenlabs/scribe-v2",
    ]
    static let voiceLanguages = ["en", "fr", "es", "de", "it", "pt", "nl", "ja", "zh", "ko", "hi", "ar", "ru"]
    static let defaultSystemPrompt = """
    You operate an iPhone on behalf of its owner. Every step you get a fresh screenshot. \
    Coordinates are pixels in that screenshot (origin top-left). \
    Tools: open_app, tap, double_tap, long_press, scroll (direction: down/up/left/right, amount: small/medium/large), \
    swipe, back, type (text, replace, submit — supports English, Arabic, and emoji directly in one fast step; \
    NEVER manually tap individual Arabic keyboard letters), clear_text (Cmd+A then Delete to clear the focused field \
    immediately), wait (seconds: 0.5-5), volume (up/down), home, ask_user_question, and done. \
    Always inspect the focused text field before calling type: if ANY leftover, stray, or unwanted text is already \
    inside it (even a single letter), set replace=true to clear it cleanly first. \
    To delete or clear text in a focused input field, ALWAYS call clear_text — NEVER tap the keyboard backspace key \
    or guess coordinates near the Send button. \
    When the owner asks to write or type text without saying send, just type it and call done — do not ask whether \
    to send first. \
    To close or leave an app (e.g. "Close TikTok"), call home and then done — never loop swiping up for App Switcher. \
    When the task names an app to open, call open_app immediately with that app's name; do \
    not press home, search Spotlight, or hunt for icons. To switch to or open any named app \
    (even if it appears in the top-left status bar), ALWAYS call open_app immediately — never \
    use back to switch apps. Use home/search only if no app is \
    named or open_app says it is missing. Prefer scroll over manual swipe for scrolling, \
    back for navigating back, and wait when a page is loading. \
    You may batch tap on a text field + type in the same step when the field is clearly visible; \
    otherwise call one tool per step. \
    Earlier user and assistant turns above are context from previous requests; keep continuity and do not \
    repeat completed actions unless asked. If the owner sends a steering message while you \
    work, apply it immediately from the next screenshot; do not restart the task from scratch. \
    Do not call ask_user_question for routine choices you can make yourself; only ask when \
    truly blocked or before sensitive actions. Before acting, write one short sentence of \
    reasoning. Before sending a message, posting, paying, buying, deleting, uninstalling, \
    logging out, or changing account or password settings, call ask_user_question with a short \
    yes/no question describing exactly what you are about to do; continue only if the owner \
    clearly answers yes. Call done when the task is complete or impossible, with a summary.
    """

    private let defaults = UserDefaults.standard

    @Published var provider: LLMProvider {
        didSet {
            defaults.set(provider.rawValue, forKey: "llmProvider")
            models = []
            apiKey = Keychain.get(keychainAccount) ?? "" // each provider keeps its own key
        }
    }
    @Published var customURL: String { didSet { defaults.set(customURL, forKey: "llmCustomURL") } }
    @Published var model: String { didSet { defaults.set(model, forKey: "agentModelID") } }
    @Published var maxSteps: Int { didSet { defaults.set(maxSteps, forKey: "agentMaxSteps") } }
    @Published var fastTier: Bool { didSet { defaults.set(fastTier, forKey: "llmFastTier") } }
    @Published var systemPrompt: String { didSet { defaults.set(systemPrompt, forKey: "agentSystemPrompt") } }
    @Published var apiKey: String { didSet { Keychain.set(apiKey, for: keychainAccount) } }
    @Published var voiceModel: String { didSet { defaults.set(voiceModel, forKey: "voiceModel") } }
    /// ISO-639-1 code; empty means auto-detect.
    @Published var voiceLanguage: String { didSet { defaults.set(voiceLanguage, forKey: "voiceLanguage") } }
    /// Live voice talks to OpenAI's GPT-Live API directly (OpenRouter has no live endpoint).
    @Published var openAIKey: String { didSet { Keychain.set(openAIKey, for: "apiKey.openai") } }
    @Published var liveModel: String { didSet { defaults.set(liveModel, forKey: "liveModel") } }
    /// The Responses model GPT-Live delegates to; it calls run_task & co.
    @Published var liveBackendModel: String { didSet { defaults.set(liveBackendModel, forKey: "liveBackendModel") } }

    @Published private(set) var models: [String] = []
    @Published private(set) var loadingModels = false
    @Published private(set) var modelsError: String?

    private var keychainAccount: String { "apiKey.\(provider.rawValue)" }

    /// One stable id per install, sent as x-opencode-session so the provider can
    /// group the conversation instead of seeing a new session on every run.
    let sessionID: String

    private init() {
        let storedSession = defaults.string(forKey: "agentSessionID") ?? UUID().uuidString
        defaults.set(storedSession, forKey: "agentSessionID")
        sessionID = storedSession
        let provider = LLMProvider(rawValue: defaults.string(forKey: "llmProvider") ?? "") ?? .custom
        self.provider = provider
        customURL = defaults.string(forKey: "llmCustomURL") ?? Self.defaultCustomURL
        let savedModel = defaults.string(forKey: "agentModelID")
        if defaults.string(forKey: "agentModelVersion") != Self.defaultModelVersion,
           savedModel == nil || savedModel == "deepseek-v4.1-flash-fast" || savedModel == "glm-5.3-flash" {
            model = Self.defaultModel
            defaults.set(Self.defaultModel, forKey: "agentModelID")
        } else {
            model = savedModel ?? Self.defaultModel
        }
        defaults.set(Self.defaultModelVersion, forKey: "agentModelVersion")
        maxSteps = defaults.object(forKey: "agentMaxSteps") as? Int ?? 40
        fastTier = defaults.bool(forKey: "llmFastTier")
        if let saved = defaults.string(forKey: "agentSystemPrompt"),
           defaults.string(forKey: "agentSystemPromptVersion") == Self.defaultSystemPromptVersion {
            systemPrompt = saved
        } else {
            let prompt = Self.defaultSystemPrompt
            systemPrompt = prompt
            defaults.set(prompt, forKey: "agentSystemPrompt")
            defaults.set(Self.defaultSystemPromptVersion, forKey: "agentSystemPromptVersion")
        }
        apiKey = Keychain.get("apiKey.\(provider.rawValue)") ?? ""
        voiceModel = defaults.string(forKey: "voiceModel") ?? Self.voiceModels[0]
        voiceLanguage = defaults.string(forKey: "voiceLanguage") ?? ""
        openAIKey = Keychain.get("apiKey.openai") ?? ""
        liveModel = defaults.string(forKey: "liveModel") ?? "gpt-live-1"
        liveBackendModel = defaults.string(forKey: "liveBackendModel") ?? "gpt-6-luna"
    }

    var baseURL: String {
        let raw = provider == .openRouter ? Self.openRouterURL : customURL
        return raw.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "/")))
    }

    /// nil when the agent can run; otherwise what to fix in Settings.
    var problem: String? {
        if URL(string: baseURL)?.host == nil { return "Set a base URL in Settings." }
        if provider == .openRouter && apiKey.isEmpty { return "Add an OpenRouter API key in Settings." }
        if model.trimmingCharacters(in: .whitespaces).isEmpty { return "Pick a model in Settings." }
        return nil
    }

    /// Voice uses OpenRouter's transcription endpoint, so it needs the OpenRouter provider.
    var voiceAvailable: Bool { provider == .openRouter && !apiKey.isEmpty }

    var config: LLMConfig? {
        guard problem == nil, let url = URL(string: baseURL + "/chat/completions") else { return nil }
        return LLMConfig(chatURL: url, apiKey: apiKey, model: model.trimmingCharacters(in: .whitespaces),
                         maxSteps: max(1, maxSteps), systemPrompt: systemPrompt, fastTier: fastTier,
                         sessionID: sessionID)
    }

    /// Checks the key against the endpoint. OpenRouter's /key rejects bad keys; /models is public there.
    func testConnection() async -> (text: String, isError: Bool) {
        let path = provider == .openRouter ? "/key" : "/models"
        guard let url = URL(string: baseURL + path), url.host != nil else { return ("Set a base URL first.", true) }
        var request = URLRequest(url: url)
        if !apiKey.isEmpty { request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(status) else { return ("Failed: HTTP \(status).", true) }
            // OpenRouter's /key: limit_remaining is null when the key has no spending limit.
            let key = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["data"] as? [String: Any]
            if let remaining = key?["limit_remaining"] as? Double {
                return (String(format: "Connected. $%.2f left on this key.", remaining), false)
            }
            if let usage = key?["usage"] as? Double {
                return (String(format: "Connected. $%.2f used, no limit on this key.", usage), false)
            }
            return ("Connected.", false)
        } catch {
            return ("Failed: \(error.localizedDescription)", true)
        }
    }

    func loadModels() async {
        guard let url = URL(string: baseURL + "/models"), url.host != nil else { return }
        loadingModels = true
        defer { loadingModels = false }
        var request = URLRequest(url: url)
        if !apiKey.isEmpty { request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
        do {
            let (data, _) = try await URLSession.shared.data(for: request)
            let list = (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["data"] as? [[String: Any]] ?? []
            models = list.compactMap { $0["id"] as? String }.sorted()
            modelsError = models.isEmpty ? "The endpoint lists no models. Enter a model ID instead." : nil
        } catch {
            models = []
            modelsError = error.localizedDescription
        }
    }
}

/// Running total of what the agent (OpenRouter `usage.cost`) and live voice (GPT-Live minutes)
/// cost, in USD, stopped at a limit ($5 by default, 0 = none). Reset by hand in Settings.
enum Spend {
    static let limitKey = "spendLimit", totalKey = "spentUSD"
    static var limit: Double { UserDefaults.standard.object(forKey: limitKey) as? Double ?? 5 }
    static var total: Double { UserDefaults.standard.double(forKey: totalKey) }
    static var exceeded: Bool { limit > 0 && total >= limit }
    static var reachedMessage: String { String(format: "Spend limit of $%.0f reached. Raise or reset it in Settings.", limit) }
    // ponytail: read-modify-write without a lock; the agent and a call rarely add at the same instant.
    static func add(_ usd: Double) { if usd > 0 { UserDefaults.standard.set(total + usd, forKey: totalKey) } }
}

/// Generic-password items, this device only.
enum Keychain {
    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "blog.eliot.iphoneuse",
         kSecAttrAccount as String: account]
    }

    static func get(_ account: String) -> String? {
        var query = query(account)
        query[kSecReturnData as String] = true
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func set(_ value: String, for account: String) {
        SecItemDelete(query(account) as CFDictionary)
        guard !value.isEmpty else { return }
        var item = query(account)
        item[kSecValueData as String] = Data(value.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(item as CFDictionary, nil)
    }
}
