# Contributing to Voxwing

Start with the [example meeting](README.md#quickstart) to see how speaker labels, decisions and follow-ups fit together. Use fictional names and synthetic audio for development, diagnostics and screenshots. Keep real meetings, device identifiers, signing details, calendars and provider keys out of Git and issues.

## Build and run

Use an Apple silicon Mac running macOS 26 or later. Install the full Xcode application and select it as the active developer directory. The package requires Swift 6.2 or newer. Xcode 27.3 was used for local development. XcodeGen creates the native project from [project.yml](project.yml).

```bash
brew install xcodegen shellcheck
xcodebuild -version
swift --version
scripts/build.sh
scripts/verify-bundle.sh
```

After installation, run `open -n /Applications/Voxwing.app --args --demo` for a temporary notebook with fictional meetings. Demo mode prevents real capture, voice downloads, credential storage, agent sharing and model processing. Close it before installing another build.

To run from Xcode, run `bash scripts/prepare-voice-runtime.sh` followed by `xcodegen generate`, open `Voxwing.xcodeproj` and select the **Voxwing** scheme and **My Mac**. Add `--demo` to the run arguments for a disposable notebook. Make project changes in `project.yml`. The generated project is ignored.

The build script fetches a pinned static sherpa-onnx runtime and verifies its SHA-256 digest. The app downloads the separate model files from Settings → Voice recognition → Recognition settings. With speaker recognition and both review models installed, test the native extraction and synthetic speaker correction paths from the repo root.

```bash
bash scripts/prepare-voice-runtime.sh
VOXWING_TEST_RUNTIME=1 VOXWING_SAMPLE_TEST=local swift test --disable-automatic-resolution \
    -Xlinker "$PWD/.build/VoiceRuntime/libVoiceModels.a" \
    -Xlinker -u -Xlinker _SherpaOnnxCreateSpeakerEmbeddingExtractor -Xlinker -export_dynamic \
    -Xlinker -framework -Xlinker Accelerate -Xlinker -framework -Xlinker CoreML -Xlinker -lc++ \
    --filter 'VoiceReviewTests|VoiceDirectoryTests'
```

The release script builds an arm64 app and helper, signs both locally, verifies the bundle and produces `dist/Voxwing-macOS-arm64.zip` and its SHA-256 file. It checks the FluidAudio revision against [Package.resolved](Package.resolved). No model weights or signing credentials are required.

To install the already built app into a user-writable folder, quit Voxwing, then run the following.

```bash
mkdir -p "$HOME/Applications"
VOXWING_APPLICATIONS="$HOME/Applications" scripts/install.sh
```

The build and installer use temporary app bundles so macOS only lists the installed copy after cleanup. The installer verifies the ZIP checksum and app signature before replacing the app. It keeps the previous app in `.build/previous.*/Voxwing.app.zip` and leaves your library untouched. Changing signing identities can cause Keychain and privacy prompts. Keep the original key and the original signed app available when testing an upgrade. Never grant a new build Keychain access unless you trust it.

## Test

For fast iteration use Swift Testing. Build the helper first to exercise the stdio integration.

```bash
swift build --product voxwing-mcp --disable-automatic-resolution
VOXWING_MCP_TEST=1 swift test --disable-automatic-resolution
```

Run `scripts/check.sh` before opening a pull request. This is the [CI workflow](.github/workflows/ci.yml) entry point. It checks staged files and local Markdown links, runs ShellCheck, compiles with Swift warnings as errors, tests synthetic capture and a ten-minute timing fixture, launches a disposable loopback HTTP fixture with Python 3, builds the app, verifies signatures, checks rejection of malformed bundles and tests an isolated installation. Stage any new files first so the source check can see them. The builds and Swift tests use the working tree.

The following integration tests are optional and excluded from CI.

| Environment variable | Requirements and effect |
|---|---|
| `FINCHAUDIO_TEST_SPEECH=1` | Uses the existing English Apple Speech asset and synthesized speech. |
| `VOXWING_VOICE_FIXTURE=local` | Requires both optional models and the Samantha and Thomas system voices. Checks English and French transcription, separation and matching on a different recording. |
| `VOXWING_CODEX_SMOKE=1` | Sends a synthetic voice clip and transcript to the signed-in Codex service. Uses account quota. Run only if you intend to contact that service. |

For a focused run, pass `--filter` with a suite name such as `WorkspaceTests` or `LoopbackTests`. No automated test needs your microphone, live meeting, real calendar or API key. A synthetic pass does not verify a specific headset or conferencing app.

For native screenshots, install ImageMagick and run `scripts/screenshots.sh` on an unlocked desktop. It builds the Debug target, launches a dedicated demo process and captures only its own windows through ScreenCaptureKit. Inspect `dist/screenshots` before copying images to `assets`.

## Find the right module

| Directory | Responsibility |
|---|---|
| [Voxwing](Sources/Voxwing) | SwiftUI scenes, consent, settings, recording state, playback and workflow orchestration. |
| [FinchAudio](Sources/FinchAudio) | Core Audio discovery and taps, microphone input, aligned tracks, live clips and SpeechAnalyzer. |
| [FinchVoices](Sources/FinchVoices) | Explicit model management, local inference, attribution and matching. |
| [FinchIntelligence](Sources/FinchIntelligence) | Codex, Apple Foundation Models, HTTP providers and transcription APIs. |
| [FinchEngine](Sources/FinchEngine) | Signal normalization, calendar hints, transcripts, summaries, questions and evidence. |
| [VoxwingKit](Sources/VoxwingKit) | Notebook data, authenticated storage, search, interchange and the local bridge. |
| [FinchBridge](Sources/FinchBridge) | Read-only CLI and stdio MCP entry point. |

## Propose a change

- Explain the user-visible problem and the smallest way to reproduce it. Include a regression test for behavior changes.
- Keep provider calls, file access and downloads explicit. Test permission denial, interruption, cancellation and partial results when relevant. Avoid logging transcripts, tokens or raw provider errors.
- Include a demo screenshot for UI changes. Mention which real-device or external-service paths still need verification.
- Use the [private reporting process](SECURITY.md) for sensitive findings.

## Distribution

An ad-hoc build is for local use. A maintainer with an Apple Developer ID can set `DEVELOPMENT_TEAM` in their own shell and run `VOXWING_EXPORT_DEVELOPER_ID=1 scripts/build.sh`. This uses automatic signing and permits Xcode to update signing assets. Keep team IDs and credentials outside the repository.

For public distribution, run the checks first, sign in to Xcode with a team authorized for Developer ID distribution, set `DEVELOPMENT_TEAM` and keep the login Keychain unlocked. These steps use Xcode's automatic signing and send the archive to the Apple notary service. The ordinary build and CI do not submit anything.

```bash
mkdir -p .build
python3 -m venv .build/packaging
source .build/packaging/bin/activate
python3 -m pip install dmgbuild==2.0.0
VOXWING_NOTARIZE=1 scripts/build.sh
```

Keep the archive and run the printed `scripts/package-release.sh` command after Apple accepts the submission. If processing is pending, retry that same command. Xcode exports the app with its ticket attached. You can also give the script a trusted, already notarized `Voxwing.app` exported from Xcode.

The script checks the Developer ID signatures, ticket and Gatekeeper assessment. It then builds the ZIP and DMG, verifies the app inside each one, and writes both downloads and `SHA256SUMS.txt` under `dist/release-<version>/`. Existing release directories are never overwritten. Check a fresh install and an upgrade, then publish only those three files against the matching source tag. Keep the archive and signing logs private.
