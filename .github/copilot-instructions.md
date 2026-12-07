# VoxType

A native macOS menu bar voice-to-text app built with Swift, SwiftUI, AVFoundation, whisper.cpp, and the Accessibility API.

## Build

```sh
make build
```

## Run

```sh
make run
```

## Install

```sh
make install
```

Release build, ad hoc signature, copy to `/Applications`, open.

## Architecture (MVVM, modular)

- `VoxTypeApp.swift` — App entry point, menu bar accessory, session orchestration.
- `AppSettings.swift` — UserDefaults settings, `ModelFile` list, `AppStyle`, `HotkeyChoice`, `Snippet`.
- `HotkeyManager.swift` — Quartz Event Tap: hold to talk, double-tap hands-free, chord detection.
- `AudioRecorder.swift` — AVAudioEngine capture from the chosen device + RMS power metering.
- `AudioDevices.swift` — CoreAudio input list, device select, `MicTester`.
- `SpeechRecognizer.swift` — whisper.cpp (XCFramework binary target), English / Hinglish / Hindi, live re-decode, VAD, prompt hints. Mastering-quality resampler with mono downmix. After a 20 s trim, the earlier text goes into the prompt (English). Live typing uses LocalAgreement-2. Without live typing, the final pass decodes the whole session (60 s or less) again.
- `TranscriptRepair.swift` — Removes Whisper repeat loops, LocalAgreement prefix, custom-vocabulary spelling (exact, split words, fuzzy for English).
- `WhisperModelStore.swift` — One ggml file in Application Support: download, SHA-256, delete.
- `ModelCenter.swift` — Keeps the chosen model loaded and the VAD file present.
- `TextPostProcessor.swift` — Vocabulary spelling, voice commands, “delete that” / “undo”, snippets.
- `TranscriptFormatter.swift` — Fillers, casing, per-app style.
- `HistoryStore.swift` — History + stats JSON.
- `RecordingStore.swift` — Opt-in test recordings (WAV + Whisper text, last 30) for comparing changes.
- `UpdateChecker.swift` — GitHub Releases check.
- `SettingsView.swift` — SwiftUI Settings window.
- `OnboardingView.swift` — First-launch setup guide (mic, accessibility, model progress), `ReadyNotifier`.
- `HUDWindowController.swift` — Borderless, non-activating, always-on-top NSPanel.
- `FloatingHUDView.swift` — SwiftUI glowing capsule with live waveform bars.
- `TextInjector.swift` — AX-focused-element injection, paste synthesis, clipboard fallback.

## Permissions required

Accessibility, Microphone. Use menu bar → Check Permissions…

## Conventions

- SwiftPM package (`Package.swift`), no Xcode project needed.
- `LSUIElement = true` (menu bar accessory, no Dock icon).
- On-device recognition only (whisper.cpp). One language at a time: English (India) or Hinglish (Hindi decode + `Hinglish.romanize` to Latin).
- `make build` embeds `whisper.framework` in `Contents/Frameworks`.
- Default delivery is one insert on release (commands, snippets, styles). Live typing streams words and skips those steps.