# Third-party notices

iPhone Use Voice is a fork of EliotAndres/iphone-use-app (AGPL-3.0, see LICENSE).
The following open-source UI components were reused and adapted; their license
texts are in `Licenses/`.

## Mobile Dive (PallavAg) — Apache-2.0
Source: https://github.com/PallavAg/mobile-dive (also available under MIT up to 1.0(25)).
Files copied/adapted under `iPhoneUse/Support/`:
- `VoiceOrb.swift` (includes `VoiceEdge`), `Orb.metal`
- `VoiceLight.swift`, `VoiceGlowEngine.swift`, `VoiceGlowLayers.swift`,
  `VoiceGlowStyle.swift`, `VoiceGlowTypes.swift`, `VoiceMoodPalette.swift`,
  `VoiceGlowShaders.metal`
The bundled VoiceGlowKit driver/shader is MIT, Copyright (c) 2026 Jakub Antalik
(`Licenses/VoiceGlowKit-LICENSE.txt`). Notices: `Licenses/MobileDive-NOTICE.txt`.

## skydive-ios (JuanQuenga) — Apache-2.0
Source: https://github.com/JuanQuenga/skydive-ios
`iPhoneUse/Support/AgentGlass.swift` adapts the Metal glass renderer from
`Examples/CellUseDemo/SkydiveGlass.swift` and the view/driver pattern from
`SkydiveBloom.swift`. The orb geometry and texture were replaced with original
iPhone Use geometry and a runtime-generated abstract texture. No Skydive emblem,
logo, mark geometry, brand image or other Skydive artwork is used.
Notices: `Licenses/skydive-ios-NOTICE.txt`.

## stardive (DanielOu1208) — Apache-2.0
Inspected for its Dynamic Island phase/alert/update-rate approach; no source
files copied.

## Branding
All UI labels, icons, gradients and generated textures use iPhone Use branding
or original assets. The Skydive name and artwork are not used.
