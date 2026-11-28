<p align="center">
  <img src="assets/hero.png" alt="Cue — your free, local interview copilot" width="100%">
</p>

# Cue

A **free, open-source, 100% local** macOS assistant for technical interviews — DSA, online assessments, competitive programming, **and** behavioral/resume questions. Invisible overlay, live meeting-audio transcription, screen reading, screenshots, and AI answers — all running on your own Mac.

No accounts. No subscriptions. Your choice of a fully-local model or your own cloud API key.

> **Honest note on "invisible":** Cue hides its overlay from *default* Zoom/Meet/Teams screen-share using `NSWindow.sharingType = .none` — the same public API Cluely uses. It does **not** hide from ScreenCaptureKit-based recorders (OBS, QuickTime) on macOS 15+, and no public macOS API can. See the [invisibility limits](#invisibility--honest-limits) below.

---

## Features

- **Ask anything** — type a question, get a streamed answer in the overlay.
- **Listen** 🎙 — transcribes the meeting audio playing on your Mac ("Them") **and your microphone** ("Me"), live and on-device (whisper.cpp + Core ML). Small meters show that audio is arriving.
- **Auto-answer** ⚡ — while Listen is on, the moment the other side stops talking Cue asks the model for an answer by itself; no keypress. Switch it with the bolt on the overlay (on by default). See [how it decides](#auto-answer) below.
- **Read Screen** 👁 — OCR the screen (Apple Vision) and answer the visible question.
- **Screenshot** 📸 — drag-select a region → answered by a vision model.
- **File upload** 📎 — attach an image, PDF, or text file as context.
- **Reference Materials** — store your resume/project notes once; they're always available so the assistant can answer behavioral/resume/project questions, not just DSA.
- **Question auto-detect** — coding questions get code + complexity; behavioral/resume questions get natural, conversational answers.
- **Coding Modes** — General / Coding Interview / System Design / DSA personas.
- **Sessions + History** — a continuous scrollable log per session; past sessions are browsable.
- **Invisibility toggle** — hide the overlay from screen-share on demand.
- **Resizable overlay** — drag the bar to any size; it remembers it across launches.
- **Global hotkeys** — control it hands-free (see below).
- **Local or cloud** — run fully offline via Ollama, or bring your own OpenAI / Anthropic / Gemini key.

---

<!--
## Screenshots

Add your PNGs to assets/ with these names, then uncomment this section:

<table>
  <tr>
    <td width="50%"><img src="assets/screenshot-overlay.png" alt="The Cue overlay bar answering a question"><br><sub><b>Ask anything</b> — the overlay bar streams an answer inline.</sub></td>
    <td width="50%"><img src="assets/screenshot-listen.png" alt="Live transcription during a session"><br><sub><b>Listen</b> — live meeting-audio transcription in a session.</sub></td>
  </tr>
  <tr>
    <td width="50%"><img src="assets/screenshot-onboarding.png" alt="The Cue onboarding wizard"><br><sub><b>Onboarding</b> — first-run setup and permissions.</sub></td>
    <td width="50%"><img src="assets/screenshot-settings.png" alt="Cue settings — provider, modes, materials"><br><sub><b>Settings</b> — provider, models, modes, and reference materials.</sub></td>
  </tr>
</table>

---
-->

## Requirements

- macOS 26.5+ (Apple Silicon recommended) — this is the project's deployment
  target; lower it in the Xcode build settings if you need to run on an older macOS
- **Xcode** to build
- For local inference: [Ollama](https://ollama.com)
- For cloud inference: an OpenAI, Anthropic, or Google Gemini API key

---

## Setup

### 1. Clone and open

```bash
git clone https://github.com/abbinavv/cue.git
cd cue
open cluelyopen/cluelyopen.xcodeproj
```

The Xcode project depends on the local `OpenCluelyCore` Swift package (the core logic module, already wired) and the `SwiftWhisper` package (resolved on first build — the first build compiles whisper.cpp and takes a couple of minutes).

### 2. Whisper models (for the Listen feature)

The whisper model files (`ggml-*.bin` and their Core ML `.mlmodelc` encoders) are **not** committed (they're large). Download the ones you want into `cluelyopen/cluelyopen/` so they bundle into the app:

```bash
cd cluelyopen/cluelyopen

# Fast, real-time default:
curl -L -o ggml-base.en.bin  https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-base.en.bin
curl -L -o coreml.zip https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-base.en-encoder.mlmodelc.zip && unzip -o coreml.zip && rm coreml.zip

# Optional, more accurate: small.en / medium.en (same URL pattern)
# Optional, other languages: the multilingual models, e.g. ggml-small.bin
# (no ".en" in the name) — then pick the language in Settings ▸ Speech.
```

Core ML acceleration runs whisper on the Apple Neural Engine; the first Listen after launch does a one-time ANE compile. **Settings ▸ Speech** lists whichever models you bundled.

> whisper.cpp is compiled without optimisation in Xcode's Debug configuration, which makes transcription several times slower. It still keeps up with speech, but for daily use run the **Release** configuration (Product ▸ Scheme ▸ Edit Scheme ▸ Run ▸ Build Configuration).

### 3. Choose your model

**Option A — Local (private, free):** install Ollama and pull a coding model:

```bash
brew install ollama
ollama serve &                 # or run the Ollama app
ollama pull qwen2.5-coder:7b   # best coding model that fits a 16GB Mac
ollama pull llava              # optional: vision model for screenshots
```

If the saved model isn't installed, Cue switches to one that is. Reasoning models (qwen3, deepseek-r1, …) are asked to answer straight away rather than think first — turn that back on in Settings ▸ Provider if you prefer accuracy over speed. With Auto-answer on, starting Listen also loads the model into memory, so the first answer doesn't have to wait for that.

**Option B — Cloud (BYOK, no download):** in the app, open **Settings → Provider**, pick OpenAI / Anthropic / Gemini, and paste your API key. Your key is sent directly to that provider — never through any Cue server.

Each provider keeps its own key and its own model. The model menu on the overlay (and the pickers in Settings) list the models your key can actually use, fetched from the provider. Defaults: `gemini-3.5-flash-lite` (fast first word), `claude-sonnet-5`, `gpt-5`.

> A Claude **subscription** (claude.ai / Claude Code sign-in) is not an API key. The Anthropic provider needs a key from [platform.claude.com](https://platform.claude.com/settings/keys) (it starts with `sk-ant-api`), which is billed separately from a subscription.

### 4. Build & run

Press **▶ Run** in Xcode. The first launch shows an onboarding wizard for permissions.

### 5. Install it as an app (optional)

To have Cue in your Applications folder instead of running it from Xcode, build the Release configuration and copy it there:

```bash
xcodebuild -project cluelyopen/cluelyopen.xcodeproj -scheme cluelyopen -configuration Release build
BUILT=$(xcodebuild -project cluelyopen/cluelyopen.xcodeproj -scheme cluelyopen -configuration Release -showBuildSettings | sed -n 's/^ *BUILT_PRODUCTS_DIR = //p' | head -1)
rm -rf /Applications/Cue.app && ditto "$BUILT/cluelyopen.app" /Applications/Cue.app
```

Open it from Launchpad or Spotlight like any other app (it lives in the menu bar — the eye icon — and has no Dock icon). The copy doesn't update itself: run the three lines again after pulling or changing the code. macOS ties the permissions to the app's signing identity, so with the same signing team they don't have to be granted again.

---

## Project structure

```
OpenCluelyCore/          Swift package — pure logic, no UI, unit-tested (205 tests)
  Sources/               Settings, Modes, PromptBuilder, AnswerEngine, streaming LLM
                         clients, model catalog, the Listen pipeline
                         (SpeechSegmenter → LiveTranscriber → transcript) and the
                         auto-answer rules
  Tests/                 swift test
cluelyopen/              Xcode app target — macOS/AppKit/SwiftUI shell
  cluelyopen/            Overlay bar, splash, onboarding, settings, capture, hotkeys
assets/                  README artwork
```

The app is a menu-bar agent with no dock icon or main window — `AppCore.swift` sets
`NSApp.setActivationPolicy(.accessory)` at launch, and the UI is a floating
`NSPanel` overlay.

> **A note on names:** the app is **Cue**, but the Xcode target, bundle ID
> (`abhinav.cluelyopen`), and core package (`OpenCluelyCore`) still use the
> original project name. These are internal identifiers users never see;
> renaming them would break signing and imports for no benefit.

Run the core test suite with:

```bash
cd OpenCluelyCore && swift test
```

---

## Permissions

macOS gates the core features behind three permissions (the onboarding wizard walks you through them; you can also review them in **Settings → Permissions**):

- **Screen Recording** — required for meeting-audio capture, screen OCR, and screenshots.
- **Microphone** — lets Listen transcribe your own voice. Optional: without it Listen still transcribes the meeting audio. macOS asks the first time you press Listen. (The app is built with the Hardened Runtime, so the target must have **Audio Input** enabled under Signing & Capabilities ▸ Hardened Runtime — the `ENABLE_RESOURCE_ACCESS_AUDIO_INPUT` build setting — or macOS refuses microphone access without ever asking.)
- **Accessibility** — required for global keyboard shortcuts.

The app is **not sandboxed** (macOS forbids sandboxed apps from capturing other apps' audio/screen) and is distributed by direct build/download — not the Mac App Store. This is standard for tools of this kind.

---

## Hotkeys

| Shortcut | Action |
|---|---|
| ⌘\ | Toggle overlay |
| ⌘↩ | Send what's typed — or, if nothing is, answer the latest question Listen heard (works with Auto-answer on or off) |
| ⌘ + arrows | Move the overlay |
| double-tap ⌘ | Toggle overlay (quick gesture) |

While the overlay is hidden, only the toggle shortcuts are claimed — ⌘↩ and ⌘-arrows go to the app you're using.

---

## Auto-answer

With the bolt on (and Listen running), Cue answers the other side without being asked:

1. **They stop talking.** A turn ends when they have said something and then been quiet for 0.7 s — the same pause that ends a phrase, so it adds no waiting. If they are talking again by the time their words have been recognised, it wasn't the end.
2. **Is it worth asking?** A bare "okay", "mm-hm" or "got it, thanks" is skipped without a request. Anything phrased as a question or a request ("Explain that."), or with some substance to it, goes to the model together with the conversation so far.
3. **Each request is about what's new.** The transcript the model gets marks where the part not yet answered begins, and it is asked to answer that part, building on what it answered before. So a follow-up like "and what's the time complexity of that?" gets just that; "and add unit tests for it too" gets just the tests; and a later "take your time" can never take the place of the question before it.
4. **The model may decline.** It is told to reply `NO_ANSWER` when the new part asks nothing of you (small talk, a sentence that is clearly unfinished). That reply — also in the model's own words, such as "No answer is needed." — is recognised and never shown; the status line says so, and ⌘↩ still answers on demand. What was declined is included again in the next request, so a question spoken in several pauses is answered whole once it is complete.
5. **Nothing you are reading is cut short.** An automatic answer is fetched in the background and comes on screen only when the model has really begun to answer *and* the screen is free. If another answer is still streaming — one you asked for, or an earlier automatic one — it waits and follows it. Only a question you type yourself replaces what is on screen.

Answers are filed in the conversation where they were asked for (as `Cue:` lines), so later requests see what has been dealt with even if the other side kept talking while an answer was being written.

On an M-series Mac in the Release configuration, the end of a turn is noticed about 0.9 s after their last word (0.7 s of quiet + ~0.2 s to recognise the phrase); the first words of the answer then take however long your model takes to start — around a second with a fast cloud model. Only the meeting audio ("Them") triggers it; your own microphone never does. A local model writes one answer at a time, so there a follow-up waits for the answer before it to finish.

Turn it off with the bolt, or in **Settings ▸ Speech**, if you'd rather ask with ⌘↩ each time — for instance to keep a cloud provider from being sent the conversation every time they pause.

---

## Troubleshooting

**Listen shows nothing.** While listening, two small meters appear next to "Session": a speaker (meeting audio) and a microphone. If a meter moves, audio is arriving; an orange icon means that source isn't capturing — hover it for the reason. Common ones:

- *Meeting audio needs the Screen Recording permission* — grant it in System Settings, then quit and relaunch Cue.
- *macOS reports no active display* — the screen is locked or asleep. ScreenCaptureKit can't capture then; Cue keeps retrying and picks up as soon as you unlock.
- *Microphone access is turned off* — enable Cue under System Settings ▸ Privacy & Security ▸ Microphone.
- Without headphones the microphone also hears your speakers. Cue recognises that echo and leaves it out, so the other person's words aren't repeated under "Me".

**No answer.** The status line under the conversation says which provider failed and why (rejected key, unknown or retired model, Ollama not running, …). Pick another model from the model menu, or check Settings ▸ Provider.

**Auto-answer doesn't answer.** Check that the bolt is yellow and that the *meeting audio* meter moves (your microphone alone never triggers it). "Nothing to answer in what they just said" means the model judged that no reply was called for — press ⌘↩ to get one anyway. Any other message on the status line is the provider's error, the same as for a typed question.

**Checking from a terminal (Debug builds).** The app can run its real Listen or Ask path headlessly and write what the overlay would have shown to a log:

```bash
APP=path/to/cluelyopen.app
open -W -n "$APP" --args -CueSelfTest listen -CueSelfTestSeconds 25 -CueSelfTestLog /tmp/cue.log   # play or say something meanwhile
open -W -n "$APP" --args -CueSelfTest ask -CueSelfTestQuestion "What is a hash map?" -CueSelfTestLog /tmp/cue.log

# Play a recording in as the meeting audio — exercises transcription and Auto-answer without a call:
say -o /tmp/q.aiff "Can you explain what a hash map is?" && afconvert -f WAVE -d LEI16@16000 -c 1 /tmp/q.aiff /tmp/q.wav
open -W -n "$APP" --args -CueSelfTest listen -CueSelfTestSeconds 15 -CueSelfTestAudio /tmp/q.wav -CueSelfTestLog /tmp/cue.log
```

---

## Invisibility — honest limits

`NSWindow.sharingType = .none` hides the overlay from **default** Zoom/Meet/Teams screen-share (the common case). It does **not** hide it from ScreenCaptureKit-based recorders (OBS, QuickTime) on macOS 15+ — there is no public macOS API that defeats those, and Cluely has the identical limitation. It also does not hide the window from your own local screenshots on your own Mac (that's expected macOS behavior). Use the invisibility toggle before sharing your screen, and test against your specific setup.

---

## Privacy

- **Local mode:** everything runs on your Mac. Transcription (whisper.cpp) and OCR (Apple Vision) are on-device; the only network call is to Ollama on `127.0.0.1`.
- **Cloud mode:** your prompts and API key go directly to the provider you chose. No Cue server is involved in any mode.
- Your resume/materials and API keys live in local app storage (the app's preferences, unencrypted), not in this repository.
- During Listen, your microphone and the Mac's audio are transcribed on-device; the audio itself is never stored or sent anywhere. The resulting transcript is sent to your chosen model when you ask for an answer — and, with **Auto-answer** on (the default), each time the other side stops talking after saying something of substance. Turn Auto-answer off to send it only when you ask.

---

## License

Open source. Use responsibly and in accordance with the rules of any assessment or interview you participate in.
