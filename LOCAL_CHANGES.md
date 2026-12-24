# iPhone Use Voice — local changes on top of EliotAndres/iphone-use-app v0.2

Base: https://github.com/EliotAndres/iphone-use-app (AGPL-3.0), commit 57c6f9e
snapshot (v0.2, iOS 26.0+).

## Why

- The release build needs LocalDevVPN for free Apple IDs; Apple removed it from
  the App Store in December 2026.
- The voice prompt used OpenRouter transcription and single-shot recording, not
  a continuous conversation.
- The Talk button talked to OpenAI GPT-Live (paid, not wanted).
- There was no hard confirmation gate before taps on Send/Pay/Delete controls.

## Changes

| File | Change |
|---|---|
| `iPhoneUse/Device/WireGuardTunnel.swift` (new) | Localhost WireGuard responder + packet reflector (CryptoKit + BLAKE2s). Keys in Keychain; exports a WireGuard profile routing only `10.7.0.1/32` to `127.0.0.1:51820`. Relay/packet code adapted from skydive-ios PR #19 (Apache-2.0, cheikhbayeba7) after LocalDevVPN's removal. |
| `iPhoneUse/Device/Connection.swift` | New `.wireGuard` VPN mode (default). Starts relay; clearer errors when the tunnel is off. Built-in VPN falls back to WireGuard. |
| `iPhoneUse/Settings/SettingsView.swift` | Phone Connection: WireGuard profile export (ShareLink), instructions. Hands-free language picker. Removed the GPT-Live/OpenAI key UI and disabled composer mic for custom providers. |
| `iPhoneUse/Agent/HandsFree.swift` (new) | On-device continuous speech mode: `SFSpeechRecognizer` streaming (en-US/ar-SA), silence-based turns, local stop commands, early `open <app>`, barge-in redirection, `AVSpeechSynthesizer` replies, spoken `ask_user_question`, auto-resume. `HandsFreeBar`, `StartHandsFreeIntent`, `StopHandsFreeIntent`. |
| `iPhoneUse/Agent/AgentView.swift` | Talk/Hang Up toolbar button now toggles HandsFree; new bar; removed GPT-Live alert. |
| `iPhoneUse/Agent/RunAgentIntent.swift` | Siri/Shortcuts phrase "Talk to iPhone Use" for hands-free start. |
| `iPhoneUse/Agent/LLMSettings.swift` | Default provider is Custom, base URL `https://opencode.ai/inference/go/openai/v1`, model `deepseek-v4.1-flash-fast`; `LLMConfig.sessionID`; stricter system prompt (confirm before send/pay/delete/logout/account changes). |
| `iPhoneUse/Agent/Decide.swift` | Sends `User-Agent` and `x-opencode-session` (OpenCode Go asks for a stable session id). |
| `iPhoneUse/Agent/PhoneAgent.swift` | Vision OCR gate: taps whose on-screen label matches Send/Pay/Delete/… ask yes/no before tapping; declining ends the run. Does not open our app (keeps target app in front). |
| `iPhoneUse/Support/SetupBootstrap.swift` (new) | One-time `Documents/bootstrap.json` import into settings/Keychain, then deletes it. Used for initial setup from the PC. |
| `iPhoneUse/App.swift` | Calls SetupBootstrap at launch. |
| `iPhoneUse/Info.plist` | Adds `NSSpeechRecognitionUsageDescription`; mic description updated. |
| `.github/workflows/build.yml` (new) | Builds unsigned IPA on `macos-26` with prebuilt idevice; stamps bundle id `com.abdullah.iphoneagent`; drops TunnelProvider extension; uploads artifact. |

## Setup files (pushed into the app's Documents with pymobiledevice3, not in repo)

- `pairingFile.plist` — RemotePairing (RP) record generated from Linux with
  `idevice-tools rppairing pair`.
- `bootstrap.json` — `{ "baseURL": "...", "model": "deepseek-v4.1-flash-fast", "apiKey": "...", "voiceLocale": "en-US" }`; read once at launch, key moved to Keychain, file deleted.
