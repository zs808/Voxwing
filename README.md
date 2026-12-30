# Voxwing

![Voxwing — meeting notes for macOS](assets/github-social-preview.png)

Voxwing is an open-source meeting assistant for **Apple silicon Macs running macOS 26 or later**. It notices when a call starts, offers to record it, and puts a live transcript, decisions and follow-ups in one searchable notebook. It runs in the menu bar and never joins a meeting as a bot.

[**Download Voxwing for Mac**](https://github.com/RobinVivant/Voxwing/releases/latest) · [Quickstart](#quickstart) · [Build from source](#build-from-source) · [Privacy](#privacy)

## Who agreed to do what?

1. Start a call in a browser or meeting app. Check the source in Voxwing, get everyone's permission and choose how to process this recording.
2. Follow the conversation live. Bookmark the last 30 seconds if you hear something you want to check later.
3. When the call ends, open the summary. Click a colored **Speaker 1** label, listen to a sample and type a name or review a suggestion. The transcript, task owners and linked mentions update together.
4. Click the time beside a decision to see the original words. Open **Next steps** to find unfinished tasks from every meeting.

![Naming Speaker 1 as Maya Chen in the speaker editor updates the task owner and a second mention in the recap](assets/speaker-banner.png)

## Quickstart

1. Download the **DMG** from [GitHub Releases](https://github.com/RobinVivant/Voxwing/releases/latest). Open it and drag Voxwing to **Applications**. If you prefer the ZIP, extract it and move the app to the same folder.
2. Launch Voxwing from Applications. Choose **Get started** to enable your settings or **Open example** to explore the app. No account or model download is required.
3. In the example meeting, click **Speaker 1**, choose **Use name** and save. Look for Maya Chen in **Next steps**, then click **18:12** to jump to the line that assigned the work. You can reopen the example from **Help → Show Example Meeting**.

Both downloads contain the same Developer ID–signed, Apple-notarized app. To check a download, compare its `shasum -a 256` output with the matching line in `SHA256SUMS.txt` on the release.

## Build from source

Build from source with the full Xcode installation, Swift 6.2 or newer and [XcodeGen](https://github.com/yonaskolb/XcodeGen). Use an Apple silicon terminal and select Xcode in **Settings → Locations → Command Line Tools**. The build downloads Swift dependencies. Voxwing ships without model weights.

```bash
git clone https://github.com/RobinVivant/Voxwing.git
cd Voxwing
brew install xcodegen
scripts/build.sh
scripts/install.sh
```

The local build is ad-hoc signed. The installer verifies the app and its helper, copies the app to `/Applications/Voxwing.app` and opens it. If you prefer a personal Applications folder, see the [build guide](CONTRIBUTING.md).

To explore a temporary library without touching your notebook, run `open -n /Applications/Voxwing.app --args --demo` after installation. Demo mode disables recording, model installation and access to saved credentials.

## Screenshots

The native windows below use fictional meeting data. The live view uses simulated recording events.

| Live captions and controls | Summary with linked speakers |
|---|---|
| <img src="assets/screenshot-macos-live.png" width="430" alt="Dark recording window with microphone and call meters, pause, bookmark and interim captions"> | <img src="assets/screenshot-macos-summary-light.png" width="430" alt="Light meeting window with decisions, tasks, open questions and timestamps"> |
| **Search the transcript** | **Ask across meetings** |
| <img src="assets/screenshot-macos-transcript.png" width="430" alt="Transcript with time and speaker filters"> | <img src="assets/screenshot-macos-ask.png" width="430" alt="A question answered with clickable passages from selected meetings"> |
| **Next steps** | **Provider settings** |
| <img src="assets/screenshot-macos-tasks.png" width="430" alt="Open tasks grouped by meeting with owners and deadlines"> | <img src="assets/screenshot-macos-settings.png" width="430" alt="Codex selected in the Intelligence settings for GPT-6.3 Astra"> |

[Menu bar](assets/screenshot-macos-menu.png) · [First launch](assets/screenshot-macos-welcome.png) · [New recording](assets/screenshot-macos-record.png) · [Dark mode](assets/screenshot-macos-summary-dark.png) · [Speaker editor](assets/screenshot-macos-speaker.png) · [After naming](assets/screenshot-macos-named.png)

## Choose how to process a meeting

**Local excerpts** works without a model or account. It pulls out original passages, commitments and questions. For live captions, use an available Apple Speech language or choose an audio provider when you start recording. If neither is ready, keep the audio and transcribe it later.

| Option | What it does |
|---|---|
| Apple Speech and Apple Intelligence | Live captions and file transcription with installed speech assets. Optional text summaries on supported Macs. |
| Ollama | Connects to an existing local server and lists installed models. Models that advertise audio can accept WAV clips. |
| Local OpenAI-compatible | Connects directly to a trusted loopback API for text, audio or a dedicated transcription model. |
| Codex | Uses the official signed-in Codex CLI. Look for the waveform icon when choosing an audio model. |
| OpenAI API and OpenRouter | Use your own API key. Pick from the model catalog or enter an ID. |
| Custom API | Point to an HTTPS OpenAI-compatible API root and choose Chat Completions or Responses. |

You can use one audio-capable model for both tasks or pair a speech endpoint with a text model on the same API. **Settings → Intelligence** has the details. Model formats and audio limits vary. See [provider setup and worked examples](docs/providers.md).

## Capture, review and share

- **Call detection** checks for sustained audio input and output in the same app. Include unfamiliar apps, ignore selected apps, or start a microphone-only or all-Mac recording manually. Optional calendar reminders and a recording countdown are available.
- **Speaker suggestions** can use a direct address, an active-speaker label from a supported call app or an explicitly saved voice profile. Offline speaker separation and multilingual Parakeet transcription are optional. Confirm names before relying on them.
- **Voice contacts** in Settings → Voice recognition → Voice library shows sample coverage and suggested next steps. Three independent clips from two meetings, consistency with the speaker, separation from others and usable dual-model examples contribute up to 30, 20, 20, 10 and 20 points respectively. This score guides recording choices and does not estimate accuracy. Review a clip before adding it. Older vectors have no recoverable audio unless a recording or reference is available.
- **Voice references** are saved locally by default with approved samples from eligible meetings. Use Fill missing references to recover up to six seconds per contact, or open Samples → Link original recordings to locate older clips without replacing reference audio. Voxwing checks stored voiceprints before linking legacy clips and skips private meetings. Sample rows show the recording score saved at enrollment or recalculated from the linked clip. Sending a reference to a model still requires a separate selection.
- **Local speaker review** uses CAM++ on eligible solo speech and ERes2NetV2 for conflicts. Confirm or keep individual turns in Transcript. Use Identify speakers after changing samples. Switch versions beside the meeting title. Clearing suggestions affects only this meeting. The build script verifies and links the static runtime. The two optional models are installed separately in Settings → Voice recognition → Recognition settings.
- **Review** with adjustable-speed playback, per-track mute, bookmarks, speaker merging, transcript corrections and a previous version you can restore. Use meeting templates or your own instructions for model summaries.
- **Organize** with full-text search, tags, pins, archives and open or completed tasks. Ask a question about a single meeting or a selected group.
- **Import** a recording, the audio from a movie, UTF-8 text, Markdown, SRT or WebVTT. **Export** Markdown, plain text, SRT, WebVTT or JSON. Copy a follow-up to your clipboard and review it before sharing.
- **Import transcript** (Command-Shift-V) creates a meeting without a recording. Paste the text or choose a file, check the speaker labels and time range, then save it with an optional local summary.

See the [user guide](docs/guide.md) for recording, keyboard shortcuts and troubleshooting.

## Recording and import workflows

Open **Settings → Voice recognition → Recognition settings** to turn automatic identification on or off for completed recordings and imports. Both use the same local speaker grouping, noise filtering and verification. Choose **Voice library** to manage contacts and samples. Select **Identify speakers** to choose which local voice samples to use. Additional guest names appear only as manual choices. This rebuilds the roster from individual turns without using previous names, groups, or assignments. Both voice models must agree on acoustic similarity before turns can share a group. Both encoders check each turn on its original audio and a second rendering. A disagreement between likely speakers goes to individual review and cannot become a sample. For unresolved turns, a candidate must score at least 0.45 and 0.40 on the two models both on average and on a majority of turns. Up to three names within 0.12 of the best combined mean are shown. Review a single possible match, multiple ranked candidates, or a possible new participant. The two model scores are cosine similarities, not probabilities. Short, overlapping or unavailable audio and suspected noise are listed separately. Select individual turns there to mark them as noise in one batch. Listen before applying a decision to a whole group or marking noise. Only the representative excerpt can become a new sample. Starting a run creates one version. Saving the review updates that version and ends the run.

**Recording conditions.** The sample manager estimates recording level, steady background, possible late reflections and clipping. Filter samples by condition or inspect possible mislabels. Flags do not delete samples. Legacy conditions are measured on demand when the original recording is available. Estimates describe the signal and cannot identify the room or microphone.

**Cross-checking voices.** The adaptive copy uses bounded gain, low-frequency filtering and gentle attenuation of background and delayed energy. It exists only in memory. Selecting enhanced audio prefers an existing enhanced track for the second check. Identification always crops, auditions and enrolls the original. Close reference voices require greater separation. For a clear long turn just short of a margin, agreement by both encoders on both paths can qualify when at least two different recordings independently support the identity. This exception does not apply to brief or disputed audio. Candidate scores show original-audio similarities.

**Intelligence** selects the shared transcription engine. **Recording** controls audio enhancement, storage and meeting splits. Live transcription reuses completed text. Automatic recaps are off by default.

Automatic calls stay local by default. In **Recognition settings**, enable **Process automatic calls** for the selected provider and allowlist. Batch imports stay local.

**Speech enhancement** runs on closed tracks. Auto creates a separate copy when the estimated loudness range reaches 12 LU and at least 10% of detected speech windows are quieter than −30 LUFS, with at least five 3-second speech windows. These are heuristics. Playback and transcription prefer enhanced audio when available. Voice comparison defaults to the original. Adjust these defaults under **Audio sources and storage**.

**Audio compression** saves 16 kHz mono tracks as AAC in M4A at 24, 32 (default) or 48 kbps. Auto archives recordings of at least 30 seconds. Voxwing verifies the decoded frame count before dropping its PCM copy. Enable **Also keep uncompressed tracks** to retain both. The retention policy covers original and enhanced versions. Existing meetings and external source files are unchanged.

When compression is enabled, Codex audio requests use temporary MP3 clips at the selected bitrate. Install LAME with `brew install lame` before launching Voxwing. If the encoder is unavailable or fails, Voxwing uses WAV. Other providers retain their existing audio formats. Compression does not authorize sending audio.

## Privacy

Get consent before recording, saving a voice profile or sharing meeting content. App capture can include other browser tabs. **All Mac audio** can include notifications and unrelated conversations. Call detection checks activity flags without opening an audio tap.

Voxwing encrypts notes, transcripts, settings and saved voice profiles with AES-256-GCM. The notebook key and API keys live in Keychain. **Audio files are separate and unencrypted by Voxwing.** Use FileVault and choose a retention policy in **Settings → Privacy**.

Cloud requests require confirmation. Mark a meeting **Private** to block cloud processing and agent access. A local API can still process it, so only configure servers you trust. See [data handling](docs/privacy.md) and [security reporting](SECURITY.md).

## Local agent access

The bundled read-only `voxwing-mcp` helper can list shared meetings, search transcripts, fetch a recap and read open follow-ups. Access starts off. Under **Settings → Agent access**, select individual meetings or allow all completed, non-private meetings for this launch. Any process running as your Mac user can read those shared records while access is on.

[Set up an MCP client or use the command line](docs/agents.md).

## Development

[Contributing and verification](CONTRIBUTING.md) · [Release notes](CHANGELOG.md) · [macOS CI](.github/workflows/ci.yml) · [Report a bug](https://github.com/RobinVivant/Voxwing/issues/new/choose)

## License

Voxwing is available under the [MIT License](LICENSE). [FluidAudio](https://github.com/FluidInference/FluidAudio) and the [optional speech models](App/Licenses/Optional%20Models.txt) have separate licenses and [attributions](App/Licenses).
