# Tiko for Mac

Say **“Hey Tiko”**, double-tap the right Option key or type into the menu bar. Tiko can run timers, open apps, read a page aloud and help you work across apps. Voice recognition and all six voices run on your Mac.

<img align="right" src="design/panel.png" width="285" alt="Tiko showing two reminders and a timer with cancel buttons">

## Install

[Download Tiko.zip](https://github.com/ayushmaninbox/tiko/releases/latest/download/Tiko.zip) · [Releases and checksums](https://github.com/ayushmaninbox/tiko/releases/latest)

Requires Apple silicon and macOS 26 or later. The ZIP is about 329 MiB including the local voice models.

1. Unzip the download and move Tiko to Applications.
2. Open Tiko. This community build is ad hoc signed and has no Apple notarization. If macOS blocks it, review the source and release checksum before deciding whether to allow it in System Settings → Privacy & Security.
3. In **Start here**, try typing right away or enable the microphone for hands-free use. Choose **Get** if macOS needs speech recognition files.
4. Check the Apple Intelligence card. **Verified on this Mac** means the model answered a local test correctly. If you see **Waiting for macOS**, stay on Wi-Fi and power, open Siri settings and check that both languages match. [Apple’s setup guide](https://support.apple.com/en-us/121115) covers supported devices and languages. The setup window checks again automatically while active.
5. In **Voice & access**, pick a voice and optionally train your wake word. Allow Accessibility for typing and clicking. Screen Recording enables text recognition, visual targeting and screen questions. You can skip permissions for features you don’t use.

No account or paid API is required for local commands. Under **Online AI**, use ⌘V or **Paste** in the matching field, then **Connect** to enable an optional provider. Tiko supports [Gemini](https://aistudio.google.com/apikey) and [Groq](https://console.groq.com/keys) connections for online answers and multi-step tasks. Provider quotas and billing depend on your account. Apple Intelligence can answer questions and summarize visible text locally when the system model is ready. Leave both keys empty and use **Setup → Test locally** to check. The cloud planner and Gemini image analysis are unavailable in this mode. Direct commands work independently of the language model.

<br clear="right">

## Try it

| Say | What happens |
| --- | --- |
| “Remind me in 30 seconds to stretch” | Only the countdown appears beside Tiko. Hear the task when time runs out. Open the menu yourself to see and cancel individual timers. |
| “Open YouTube” | Tiko sends the home address directly to your browser. |
| “Play Fake Plastic Trees by Radiohead on Spotify” | Tiko looks for a matching title and artist. |
| “Play the song on top, Fake Plastic Trees” | With Spotify in front, Tiko looks for the green Play button on the matching result. This needs screen reading and Accessibility. |
| “Read this page” | Tiko reads visible text aloud. |
| “Pause the song on Spotify and quit Spotify” | Tiko targets the running Spotify app and checks whether it closed. |
| “Test Apple Intelligence” | Checks the on-device model. When ready, it runs a local arithmetic prompt. |
| “Change your voice” | Opens voice settings. |
| “Stop” | Interrupts the current task. |

Keep Tiko running for timely reminders. Outstanding reminders are saved between launches and checked again after sleep. Delivery can wait until Tiko finishes a request or the Mac unlocks.

## Data and controls

- Wake detection, transcription, speech synthesis and the dedicated Spotify match run locally. The release does not save microphone recordings or a debug transcript. Turn off listening in the menu at any time.
- Online models can receive requests, recent conversation, saved preferences, app and window details, screen text and action results. Visual tasks can send screenshots to Gemini. Leave the key fields empty to keep AI processing local. Searches, music services, websites and weather lookups still use the network. The morning brief can use Calendar with permission and your saved city for Open-Meteo.
- Tiko stores memory, learned routines and optional API keys in `~/Library/Application Support/Tiko/`. The keys are in a local plaintext file named `keys.json` with owner-only permissions. Memory and routines may contain personal information. Say “open your memory” to inspect your notes. Reminders and settings live in macOS user defaults.
- App automation can act directly. Some actions prompt for confirmation. Watch the target app, especially around messages or purchases. A changed layout, hidden control or ambiguous title can prevent a match.

## Build from source

Use the macOS 26 SDK and Swift command-line tools on an Apple silicon Mac.

```sh
git clone https://github.com/ayushmaninbox/tiko
cd tiko
./build.sh
Tests/check.sh
open .build/Tiko.app
```

The build downloads and verifies the pinned speech runtime, wake model and Kokoro model. Tests use synthesized speech and render a sample reminders panel in `.build/reminders.png`.

## License

Tiko is MIT licensed. See [LICENSE](LICENSE) and [third-party notices](Resources/) for Clicky, sherpa-onnx, ONNX Runtime and Kokoro.
