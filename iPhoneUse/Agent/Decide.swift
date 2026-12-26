//
//  Decide.swift
//  iPhoneUse
//
//  One agent step without the device: (task, chat history, screenshot, apps) -> one tool call.
//  PhoneAgent.loop calls it on the phone; scripts/eval.sh calls the same code on the Mac against
//  saved screenshots (evals/). Keep it free of UIKit and device code so both can compile it.
//

import Foundation
import ImageIO

enum Decide {
    struct Decision {
        /// Assistant message with (usually) one tool call; already appended to `messages`.
        var reply: [String: Any]
        /// The screenshot as the model saw it; tool call coordinates are pixels in `image.size`.
        var image: (data: Data, size: CGSize)
        var timing: String
        /// Service tier OpenRouter reports it used ("fast" when the fast tier served the request).
        var tier: String
    }

    static let imageWidth: CGFloat = 450

    /// OpenRouter cost of every request so far, in USD, from each response's `usage.cost`.
    // ponytail: unsynchronized global, fine while decisions run one at a time; per-call results if they go parallel.
    nonisolated(unsafe) static var spent = 0.0
    nonisolated(unsafe) static var reasoningRequired: Set<String> = []
    /// Transient transport failures worth retrying without surfacing an error.
    static let transientErrors: Set<URLError.Code> = [
        .timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost,
        .cannotFindHost, .dnsLookupFailed, .dataNotAllowed, .internationalRoamingOff,
        .callIsActive, .secureConnectionFailed, .resourceUnavailable,
    ]

    /// The conversation a run starts with. Keep earlier text turns as context; the
    /// installed apps are not listed (706 apps were ~13k tokens a step); `open_app`
    /// takes a name and `appBundleID` resolves it on the phone.
    static func firstMessages(task: String, config: LLMConfig, previous: [[String: String]] = []) -> [[String: Any]] {
        var messages: [[String: Any]] = [["role": "system", "content": config.systemPrompt]]
        for turn in previous {
            if let role = turn["role"], let content = turn["content"], !content.isEmpty {
                messages.append(["role": role, "content": content])
            }
        }
        messages.append(["role": "user", "content": "Task: \(task)"])
        return messages
    }

    private static func cleanAppName(_ s: String) -> String {
        let stripped = s.unicodeScalars.filter { scalar in
            switch scalar.value {
            case 0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069, 0xFEFF:
                return false
            default:
                return true
            }
        }
        return String(String.UnicodeScalarView(stripped))
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .replacingOccurrences(of: "ـ", with: "")
            .replacingOccurrences(of: "أ", with: "ا")
            .replacingOccurrences(of: "إ", with: "ا")
            .replacingOccurrences(of: "آ", with: "ا")
            .lowercased()
    }

    private static let canonicalAppBundles: [String: String] = [
        "facetime": "com.apple.facetime", "فيس تايم": "com.apple.facetime", "فيستايم": "com.apple.facetime",
        "safari": "com.apple.mobilesafari", "سفاري": "com.apple.mobilesafari",
        "clock": "com.apple.mobiletimer", "الساعة": "com.apple.mobiletimer", "ساعة": "com.apple.mobiletimer",
        "settings": "com.apple.Preferences", "الاعدادات": "com.apple.Preferences", "اعدادات": "com.apple.Preferences",
        "messages": "com.apple.MobileSMS", "الرسائل": "com.apple.MobileSMS", "رسائل": "com.apple.MobileSMS",
        "notes": "com.apple.mobilenotes", "الملاحظات": "com.apple.mobilenotes", "ملاحظات": "com.apple.mobilenotes",
        "calculator": "com.apple.calculator", "الحاسبة": "com.apple.calculator", "الالة الحاسبة": "com.apple.calculator",
        "whatsapp": "net.whatsapp.WhatsApp", "واتساب": "net.whatsapp.WhatsApp", "واتس اب": "net.whatsapp.WhatsApp",
        "gemini": "com.google.gemini", "جيمناي": "com.google.gemini", "جيميني": "com.google.gemini", "جيمني": "com.google.gemini",
        "chatgpt": "com.openai.chat", "شات جي بي تي": "com.openai.chat", "تشات جي بي تي": "com.openai.chat",
        "gmail": "com.google.Gmail", "جيميل": "com.google.Gmail",
        "google maps": "com.google.Maps", "خرائط جوجل": "com.google.Maps", "خرائط قوقل": "com.google.Maps", "قوقل ماب": "com.google.Maps",
        "maps": "com.apple.Maps", "الخرائط": "com.apple.Maps", "خرائط": "com.apple.Maps",
        "phone": "com.apple.mobilephone", "الهاتف": "com.apple.mobilephone", "هاتف": "com.apple.mobilephone",
        "youtube": "com.google.ios.youtube", "يوتيوب": "com.google.ios.youtube",
        "telegram": "ph.telegra.Telegraph", "تيليجرام": "ph.telegra.Telegraph", "تليجرام": "ph.telegra.Telegraph", "تلقرام": "ph.telegra.Telegraph",
        "instagram": "com.burbn.instagram", "انستقرام": "com.burbn.instagram", "انستغرام": "com.burbn.instagram",
        "snapchat": "com.toyopagroup.picaboo", "سناب": "com.toyopagroup.picaboo", "سناب شات": "com.toyopagroup.picaboo",
        "tiktok": "com.zhiliaoapp.musically", "تيك توك": "com.zhiliaoapp.musically", "تيكتوك": "com.zhiliaoapp.musically",
        "chrome": "com.google.chrome.ios", "كروم": "com.google.chrome.ios",
        "camera": "com.apple.camera", "الكاميرا": "com.apple.camera", "كاميرا": "com.apple.camera",
        "photos": "com.apple.mobileslideshow", "الصور": "com.apple.mobileslideshow", "صور": "com.apple.mobileslideshow",
        "mail": "com.apple.mobilemail", "البريد": "com.apple.mobilemail",
        "shortcuts": "com.apple.shortcuts", "الاختصارات": "com.apple.shortcuts",
        "wallet": "com.apple.Passbook", "المحفظة": "com.apple.Passbook", "محفظة": "com.apple.Passbook",
        "calendar": "com.apple.mobilecal", "التقويم": "com.apple.mobilecal",
        "contacts": "com.apple.MobileAddressBook", "جهات الاتصال": "com.apple.MobileAddressBook",
        "files": "com.apple.DocumentsApp", "الملفات": "com.apple.DocumentsApp",
        "weather": "com.apple.weather", "الطقس": "com.apple.weather",
        "reminders": "com.apple.reminders", "التذكيرات": "com.apple.reminders",
        "app store": "com.apple.AppStore", "اب ستور": "com.apple.AppStore", "متجر التطبيقات": "com.apple.AppStore",
    ]

    static func isHelperBundle(_ id: String) -> Bool {
        if id.hasSuffix(".compose") || id.hasSuffix(".runtime") || id.hasSuffix("UI") {
            return true
        }
        let helpers = [
            "Trampoline", "ViewService", "CompositionService", "UIService",
            "UISceneService", "SharingService", "ControlService", "Angel",
            "ProxService", "Extension", "Widget", "CarPlay", "CarCamera",
            "Clarity", "Stub",
        ]
        return helpers.contains { id.contains($0) }
    }

    /// Bundle id for an app name as the model wrote it: canonical alias, bundle id,
    /// then exact/prefix/substring preferring real apps over helper trampolines/extensions.
    static func appBundleID(_ name: String, in apps: [String: String]) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if apps[trimmed] != nil { return trimmed }
        let n = cleanAppName(name)
        guard !n.isEmpty else { return nil }
        if let canonical = canonicalAppBundles[n], apps[canonical] != nil {
            return canonical
        }
        let cleaned: [(id: String, name: String, helper: Bool)] = apps.map {
            ($0.key, cleanAppName($0.value), isHelperBundle($0.key))
        }
        let matchers: [(String) -> Bool] = [{ $0 == n }, { $0.hasPrefix(n) }, { $0.contains(n) }]
        for match in matchers {
            let hits = cleaned.filter { match($0.name) }
            if let hit = hits.min(by: { a, b in
                if a.helper != b.helper { return !a.helper }
                if a.name.count != b.name.count { return a.name.count < b.name.count }
                if a.id.count != b.id.count { return a.id.count < b.id.count }
                return a.id < b.id
            }) {
                return hit.id
            }
        }
        return nil
    }

    /// For the error when `appBundleID` finds nothing: names sharing a word with `name`.
    static func similarApps(_ name: String, in apps: [String: String]) -> [String] {
        let words = Set(name.lowercased().split(separator: " ").map(String.init))
        return apps.values.filter { !words.isDisjoint(with: $0.lowercased().split(separator: " ").map(String.init)) }.sorted().prefix(10).map { $0 }
    }

    /// Adds the screenshot (full-size PNG/JPEG) to `messages`, asks the model, appends its reply.
    static func next(task: String, messages: inout [[String: Any]], screenshot raw: Data, step: Int,
                     config: LLMConfig) async throws -> Decision {
        let image = try shrink(raw)
        dropOldImages(&messages, keep: 2)
        messages.append(["role": "user", "content": [
            ["type": "text", "text": "Step \(step). Screenshot is \(Int(image.size.width))x\(Int(image.size.height)) px."],
            ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64," + image.data.base64EncodedString()]],
        ]])

        let t0 = Date()
        let (reply, tier) = try await complete(messages: messages, config: config)
        let timing = String(format: "llm %.1fs%@", Date().timeIntervalSince(t0), tier == "fast" ? " fast" : "")
        messages.append(reply)
        return Decision(reply: reply, image: image, timing: timing, tier: tier)
    }

    /// Downscale so the model sees a small image; returns JPEG + its pixel size.
    static func shrink(_ data: Data) throws -> (data: Data, size: CGSize) {
        let fail = NSError(domain: "agent", code: 2, userInfo: [NSLocalizedDescriptionKey: "undecodable screenshot"])
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw fail }
        let size = CGSize(width: imageWidth, height: (CGFloat(image.height) * imageWidth / CGFloat(image.width)).rounded())
        let out = NSMutableData()
        guard let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let destination = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else { throw fail }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(origin: .zero, size: size))
        guard let small = context.makeImage() else { throw fail }
        CGImageDestinationAddImage(destination, small, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw fail }
        return (out as Data, size)
    }

    /// Old screenshots cost tokens and add nothing; keep only the latest few.
    static func dropOldImages(_ messages: inout [[String: Any]], keep: Int) {
        var seen = 0
        for i in messages.indices.reversed() {
            guard let parts = messages[i]["content"] as? [[String: Any]],
                  parts.contains(where: { $0["type"] as? String == "image_url" }) else { continue }
            seen += 1
            if seen > keep {
                messages[i]["content"] = parts.filter { $0["type"] as? String != "image_url" }
                    + [["type": "text", "text": "(older screenshot removed)"]]
            }
        }
    }

    /// One chat completion; returns the assistant message and the service tier that served it.
    static func complete(messages: [[String: Any]], config: LLMConfig, maxTokens: Int = 1536) async throws -> (reply: [String: Any], tier: String) {
        var request = URLRequest(url: config.chatURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 22
        if !config.apiKey.isEmpty { request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization") }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("iPhoneUseVoice/0.3 (iOS; phone-agent)", forHTTPHeaderField: "User-Agent")
        // OpenCode Go asks clients to send a stable id per conversation.
        if config.chatURL.host?.contains("opencode.ai") == true {
            request.setValue(config.sessionID, forHTTPHeaderField: "x-opencode-session")
        }
        var body: [String: Any] = [
            "model": config.model,
            "messages": messages,
            "tools": tools,
            "tool_choice": "auto",
            "max_tokens": maxTokens,
        ]
        // Faster, pricier serving where the model has it (e.g. Claude Opus 5); ignored elsewhere.
        if config.fastTier { body["service_tier"] = "fast" }
        let isOpenCode = config.chatURL.host?.contains("opencode.ai") == true
        // Reasoning models think before each tool call; off/low is faster (see README "Benchmark").
        // Some refuse to turn it off: retry with it on and remember the model.
        let noReasoning = config.noReasoning && !reasoningRequired.contains(config.model)
        if noReasoning {
            if isOpenCode {
                let modelLower = config.model.lowercased()
                if modelLower.hasPrefix("qwen") {
                    body["chat_template_kwargs"] = ["enable_thinking": false]
                } else if modelLower.hasPrefix("gpt-") || modelLower.hasPrefix("hy4") {
                    body["reasoning_effort"] = "none"
                } else {
                    body["reasoning_effort"] = "low"
                }
            } else {
                body["reasoning"] = ["effort": "none"]
            }
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        var received: (Data, URLResponse)?
        var lastNetworkError: Error?
        for attempt in 0..<3 {
            do {
                received = try await URLSession.shared.data(for: request)
                break
            } catch let error as URLError where attempt < 2 && Self.transientErrors.contains(error.code) && !Task.isCancelled {
                lastNetworkError = error
                try? await Task.sleep(for: .milliseconds(600 * (attempt + 1)))
            } catch {
                throw error
            }
        }
        guard let (data, response) = received else { throw lastNetworkError ?? URLError(.unknown) }
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard let message = ((json?["choices"] as? [[String: Any]])?.first?["message"]) as? [String: Any] else {
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            let bodyStr = String(data: data, encoding: .utf8) ?? ""
            if noReasoning && (statusCode == 400
                || bodyStr.contains("Reasoning is mandatory")
                || bodyStr.contains("reasoning_effort")
                || bodyStr.contains("chat_template_kwargs")) {
                reasoningRequired.insert(config.model)
                return try await complete(messages: messages, config: config)
            }
            throw NSError(domain: "agent", code: statusCode,
                          userInfo: [NSLocalizedDescriptionKey: String(bodyStr.prefix(400))])
        }
        // With a BYOK provider key OpenRouter's own cost is 0 and the provider's is in cost_details.
        let usage = json?["usage"] as? [String: Any]
        spent += (usage?["cost"] as? Double ?? 0)
            + ((usage?["cost_details"] as? [String: Any])?["upstream_inference_cost"] as? Double ?? 0)
            + ((usage?["opencode"] as? [String: Any])?["list_cost"] as? Double ?? 0)
        // Echo back only what the API accepts in history.
        let contentStr = (message["content"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let hasCalls = (message["tool_calls"] as? [[String: Any]])?.isEmpty == false
        if contentStr.isEmpty && !hasCalls && maxTokens < 2048 {
            return try await complete(messages: messages, config: config, maxTokens: 2048)
        }
        var reply: [String: Any] = ["role": "assistant", "content": message["content"] as? String ?? ""]
        if let calls = message["tool_calls"] { reply["tool_calls"] = calls }
        // OpenRouter reports the fast tier as "priority".
        let tier = json?["service_tier"] as? String ?? "default"
        return (reply, tier == "default" ? "default" : "fast")
    }

    static let tools: [[String: Any]] = {
        func tool(_ name: String, _ description: String, _ props: [String: String], _ types: [String: String] = [:], required: [String]? = nil) -> [String: Any] {
            [
                "type": "function",
                "function": [
                    "name": name,
                    "description": description,
                    "parameters": [
                        "type": "object",
                        "properties": props.reduce(into: [String: Any]()) { out, prop in
                            out[prop.key] = ["type": types[prop.key] ?? "number", "description": prop.value]
                        },
                        "required": required ?? Array(props.keys),
                    ] as [String: Any],
                ] as [String: Any],
            ]
        }
        return [
            tool("tap", "Tap a point.", ["x": "x pixel", "y": "y pixel"]),
            tool("double_tap", "Double-tap a point (e.g. zoom, like, or select word).", ["x": "x pixel", "y": "y pixel"]),
            tool("long_press", "Touch and hold a point, e.g. for a context menu.", ["x": "x pixel", "y": "y pixel"]),
            tool("scroll", "Scroll the screen in a direction (down reveals lower content).",
                 ["direction": "down, up, left, or right", "amount": "small, medium (default), or large"],
                 ["direction": "string", "amount": "string"], required: ["direction"]),
            tool("swipe", "Drag from (x1,y1) to (x2,y2); swipe up to scroll down.",
                 ["x1": "start x", "y1": "start y", "x2": "end x", "y2": "end y"]),
            tool("back", "Navigate back using iOS left-edge swipe.", [:]),
            tool("type", "Type or paste English, Arabic, or emoji text into the focused field in one fast step (never manually tap individual keyboard letters). Set replace=true to clear any existing/stray text first; set submit=true to press Return/Search after.",
                 ["text": "text to type or paste",
                  "replace": "Clear existing text in the focused field before typing (default false). Set true if ANY leftover or unwanted text is visible in the field.",
                  "submit": "Press Return/Search after typing (default false)"],
                 ["text": "string", "replace": "boolean", "submit": "boolean"], required: ["text"]),
            tool("clear_text", "Select all text in the focused text field and delete it immediately (Cmd+A then Delete). Always use this to clear/delete text in a field — never tap backspace repeatedly or guess backspace coordinates.", [:]),
            tool("wait", "Wait for loading or animation before taking the next screenshot.",
                 ["seconds": "seconds to wait, 0.5 to 5 (default 1.5)"], [:], required: []),
            tool("volume", "Press volume up or volume down.", ["direction": "up or down"], ["direction": "string"]),
            tool("home", "Go to the home screen.", [:]),
            tool("open_app", "Launch an installed app by its name as shown on the home screen.",
                 ["name": "app name, e.g. Settings, Lyft"], ["name": "string"]),
            tool("ask_user_question", "Ask the phone's owner for missing information or a decision, then wait for the answer. "
                 + "This app comes to the front while waiting, so reopen the app you were using afterwards.",
                 ["question": "the question to show the user"], ["question": "string"]),
            tool("done", "Finish.", ["summary": "what happened"], ["summary": "string"]),
        ]
    }()
}
