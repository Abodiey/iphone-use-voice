//
//  SetupBootstrap.swift
//  iPhoneUse
//
//  One-time setup for a fresh sideload: Documents/bootstrap.json can carry the
//  provider settings and API key from the setup computer. It is read at launch
//  into the normal settings store (API key into the Keychain) and deleted.
//

import Foundation

@MainActor
enum SetupBootstrap {
    private struct Payload: Decodable {
        var baseURL: String?
        var model: String?
        var apiKey: String?
        var voiceLocale: String?
        var maxSteps: Int?
    }

    static func applyIfPresent() {
        let url = URL.documentsDirectory.appending(path: "bootstrap.json")
        guard let data = try? Data(contentsOf: url),
              let payload = try? JSONDecoder().decode(Payload.self, from: data) else { return }

        let settings = LLMSettings.shared
        let hadProvider = UserDefaults.standard.string(forKey: "llmProvider") != nil
        settings.provider = .custom
        if let baseURL = payload.baseURL, !baseURL.isEmpty { settings.customURL = baseURL }
        if let model = payload.model, !model.isEmpty { settings.model = model }
        if let apiKey = payload.apiKey, !apiKey.isEmpty { settings.apiKey = apiKey }
        if let maxSteps = payload.maxSteps { settings.maxSteps = maxSteps }
        if let voiceLocale = payload.voiceLocale, HandsFree.localeChoices.contains(voiceLocale) {
            HandsFree.shared.locale = voiceLocale
        }
        try? FileManager.default.removeItem(at: url)
        appLog.notice("Applied setup bootstrap (hadProvider=\(hadProvider, privacy: .public))")
    }
}
