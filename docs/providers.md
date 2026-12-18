# Providers and audio

Choose **Settings → Intelligence**. The first selection is **Local excerpts**, which works on any transcript without an account or model. Changing the provider sets a preference. Starting a recording still defaults to **On this Mac**. Voxwing never pulls an Ollama model or starts a model server.

## Choose a recording workflow

| Processing choice | During the call | After you stop |
|---|---|---|
| On this Mac | Save the selected tracks. Use Apple Speech for live captions if enabled and available. | Transcribe with available local speech assets. Automatic summaries use the configured local option or local excerpts. |
| Transcribe in batches while recording + recap | Send each non-silent window as it fills, using the selected provider’s audio settings. | Send any remaining audio, wait for outstanding clips, then summarize the accumulated transcript. A full second pass is optional. |
| Send audio after recording + recap | Save the tracks locally. Apple Speech can show captions if available. | Send each track in clips, then send the resulting transcript for a recap. |
| Local transcript + model recap | Keep audio here. This choice requires an available local speech engine. | Send the transcript with speaker codes for the recap. |

In the recording sheet, the provider choice applies to one recording. Cloud modes require a second checkbox. **Stop provider requests** keeps local recording running. No setting can retract a completed upload. Calendar reminders and the recording allowlist alone never authorize cloud processing.

**Run workflow** on a saved recording starts one job with the provider shown on the button. For countdown recordings, a separate **Process automatic calls** switch in **Settings → Workflow → After recording** authorizes the selected provider for the current eligible apps. The switch is off by default. These two workflows exclude personal notes and voice contact samples.

During recording, **Audio per request** sets the maximum for each track. Automatic uses the same model, upload, context, reference and previously verified limits as file transcription. The starting interval appears on the recording sheet. With a 15-minute window, a 37-minute recording sends two full windows and a seven-minute tail. Pauses do not count. Microphone and system audio use independent queues and separate requests. Silent windows are skipped. The transcript updates as each batch finishes. Open AI request details to see its track, time range and status.

An explicit size or duration rejection can split just that window. A disconnect or overloaded queue stops delivery and preserves the audio and completed text. Enable the second pass only when you want the full tracks transcribed again, which uses additional quota. Automatic call recording still waits until the call ends before any configured cloud processing.

## Start with an existing local server

### Ollama

1. Start the server you already use. Check `ollama list` for installed models.
2. Select **Ollama**. The default root is `http://127.0.0.1:11434`.
3. Choose **Load models**, then select an installed chat model. A waveform indicates advertised audio input.
4. Open an example meeting and choose **Summarize**. For a text-only model, leave **Include audio with the transcript** off.

Voxwing checks `/api/tags` and `/api/show`, excludes remote models and uses the `:local` selector on `/api/chat`. Older servers without local selection or capability metadata may reject a request. Native audio uses WAV. Select shorter clips if a local model has a small context window.

### Local OpenAI-compatible

For a server such as LM Studio, select **Local OpenAI-compatible**, enter its API root including the version path, and press **Apply**. A typical root is `http://127.0.0.1:1234/v1`. Pick the API format your server implements, enter an optional key, then load models or type an ID. Check that the server actually runs that model locally.

Only `127.0.0.1`, `localhost` and `[::1]` are accepted. Voxwing uses numeric loopback, bypasses system proxies for local requests and rejects redirects. It checks the catalog for remote aliases when the server provides one. A local server can still relay requests, write logs or load weights on its own. Private meetings can use this provider.

## Cloud options

### Codex with GPT-6.3 Astra

1. Install the [official Codex CLI](https://developers.openai.com/codex/cli/) and sign in with ChatGPT outside Voxwing.
2. Select **Codex** and check the displayed executable. If needed, use **Choose** to locate the official signed native binary.
3. Click **Load models**. The waveform marks models with **Audio input**. Use the audio filter or enter a model ID if the catalog omits capability information. A known text-only model can generate recaps but cannot compare voice samples.
4. Start a new recording and choose a model workflow. For an existing recording, open **Transcript → Transcribe → Audio model**. Select **Codex** and confirm the disclosure.

Voxwing uses the selected model for import and speaker comparison. The default `gpt-6.3-astra` requests **xhigh** reasoning, including captions, transcription and recaps. This can increase latency and quota use. For an audio file outside the library, choose **Import files**, select one recording and choose **Codex**. This path and the Codex recording workflows can include up to six approved reference clips. Voxwing sends them in order before the first clip of each independent conversation, excluding the personal microphone track in a call.

**Continue in pairs** is off by default. Codex can send two consecutive clips in the same temporary conversation if both fit the estimated context and decoded audio budgets. Each clip keeps its own clock. The second turn can reuse the first turn’s speaker labels. A new pair or track starts a fresh conversation. An odd final clip runs alone. If the second turn exceeds the combined input budget, Voxwing can retry it independently without sending the first turn again. Continuity can cost extra tokens. Confirm matches before using speaker names.

Saved recordings and post-call transcription with compatible audio models through Codex or OpenAI Responses can process up to five clips concurrently. Codex and OpenAI API requests share five slots across the app, including recaps and live requests. Quota and rate limits still apply. Cancelling stops queued work and discards the temporary preview. Requests already sent may still count toward usage.

During live model captioning, Voxwing defers local speaker analysis until recording stops. In **Auto**, unresolved labels can trigger local clustering when the speaker model is available. **Audio model** compares eligible labels using short samples. Only an explicitly confirmed full pass sends the tracks to the provider again. Late or failed captions can leave gaps, so review the transcript before deleting audio.

The CLI manages its own sign-in. Voxwing uses its stdio app-server with an ephemeral, read-only session, no execution environments and no approved tools. It checks the binary signature and session properties and stops if isolation cannot be verified. Codex calls use your ChatGPT allowance. This integration depends on experimental app-server fields and macOS `sandbox-exec`. CLI changes can require a Voxwing update. The tested CLI version is `0.177.4`.

### OpenAI API

The single-recording import sheet reads the OpenAI settings independently of the default provider. It defaults to `gpt-6.3-astra` with Responses and xhigh reasoning. With compression enabled, this path uses MP3 clips when available and falls back to WAV. Responses streaming previews are provisional until completion. A truncated stream fails without resending the clip. The recap reuses the transcript. The app never switches to Codex automatically when the API key fails or credits run out.

Use a project key from the organization holding the [API credits](https://help.openai.com/en/articles/8264644-setting-up-and-managing-prepaid-api-billing). The app does not know the remaining grant balance or enforce a spending cap. Paid credits may be used after a grant is exhausted. The app does not change data-sharing or billing settings.

Select **OpenAI API**, save your key and choose a model that supports [Responses](https://developers.openai.com/api/docs/guides/streaming-responses). Voxwing streams all OpenAI generation requests, including transcripts, recaps and questions. It requests `store: false` and commits only completed answers. Existing OpenAI settings switch to Responses. Custom compatible endpoints retain their protocol picker.

For a dedicated [speech-to-text model](https://developers.openai.com/api/docs/guides/speech-to-text/), enable **Use a separate transcription model**. This uses the transcription endpoint. Selecting Astra in this field uses Responses for transcription and preserves the main model for recaps.

### OpenRouter

Select **OpenRouter**, load the public catalog and choose a model such as `openai/gpt-6.3-astra` when available. Save your API key before generation. **Browse** under the separate speech setting uses OpenRouter's [speech-to-text catalog](https://openrouter.ai/api/v1/audio/transcriptions/models). Voxwing requests routes with data collection denied. That can reduce model availability and does not guarantee zero retention.

### Custom API

Choose **Custom API** for an HTTPS service such as `https://inference.example.com/v1`. Supply a root without a final endpoint, credentials, query string or fragment. Click **Apply**, save the optional key for that address and enter a model ID. Voxwing treats this provider as cloud, including on a private network. Redirects are rejected. Use the final root directly.

## Model compatibility

Model IDs are editable. A model missing an audio marker may still accept audio. Enable the audio-only filter to see models with declared support, or turn it off and enter the ID. The server must support the selected request format and return text. Voice synthesis, realtime-only sessions and proprietary upload protocols need different adapters.

| Interface | Request and output |
|---|---|
| Chat Completions | `POST /chat/completions` with text and optionally `input_audio.data` and `input_audio.format`. Reads assistant text from `choices`. |
| Responses | `POST /responses` with text and optionally an `input_audio` part with an inline `audio_url`. Reads completed assistant output. |
| OpenAI-compatible speech | `POST /audio/transcriptions` as multipart form data with `model` and `file`. Reads JSON containing text, timed segments or words. |
| OpenRouter speech | `POST /audio/transcriptions` with JSON `input_audio` and optional timestamps or diarization. |

Leave the separate speech setting off to transcribe with the main audio model. Voxwing asks it for timed JSON. If you enable a separate speech model, it handles transcription only. Summaries, questions and any audio explicitly attached to a summary go to the main model. A speech-only service can be used via **Transcribe** on a saved recording.

**Text** assigns the start time of the clip to its entire result. Select 30-second clips for finer navigation. **Timestamps** requests `verbose_json`. **Speaker labels** asks for `diarized_json` with automatic chunking on compatible servers, or `verbose_json` with `diarize` on OpenRouter. Select only formats supported by the model. A provider returning only text cannot supply precise times or speaker boundaries.

## Recording transcription

**Settings → Intelligence → Recording transcription** defaults to **Automatic · Prefer full track**. Imports, post-call processing and retranscription plan each normalized 16 kHz mono track separately. A call with two 10-minute tracks can use one request for each. Longer recordings are divided into as few evenly sized clips as the estimated limits permit. Live captions and audio attached to recaps follow their own schedules.

- Voxwing checks transport size and available model metadata. When estimating context, it allows 10 audio and 20 transcript tokens per second, plus prompt and reference space. Actual output varies with speech density. The [OpenAI audio guide](https://developers.openai.com/api/docs/guides/audio-understanding) lists 20 minutes per recording, 50 MiB per inline data URL and 64 MiB of decoded audio across all recordings in context. The planner uses 48 kB/s to estimate cumulative decoded size.
- Explicit duration, size, context or output-limit errors allow smaller requests for the affected clip. Network interruptions, cancellations and quota errors do not trigger replay. In automatic mode, a successful reduced size can be remembered for seven days for the same model, endpoint, audio format and reference count. This local hint contains a hashed configuration identifier, a duration and an expiry.
- Choose a fixed maximum from 30 seconds to 20 minutes per provider. The old shared 5-minute default becomes automatic. Existing custom durations and explicit Codex selections are retained. You can still set 5 minutes manually. Speaker labels are scoped to one conversation.

## Local acceleration for voice matching

After matching, Voxwing combines eligible speaker IDs linked to the same voice contact. A question mark still means the suggested name is unconfirmed. A single unambiguous, already named speaker can serve as the destination. Groups with unresolved conflicts, overlaps or protected examples are excluded as sources. Different contacts can share a name. Suggested names from the meeting app alone do not establish voice identity.

For previously matched meetings, choose **More → Merge speakers matching the same voice**. This uses saved suggestions without sending audio or transcribing again. Legacy suggestions without a contact ID require a unique name across the entire voice directory. **Restore version before regrouping** restores the previous grouping. Clearing suggestions alone keeps the speaker groups. Neither operation edits the voice directory.

**Settings → Voices → Voice matching processor** applies to local regrouping and individual turn review. When all four verified Core ML packages are installed, the default is Neural Engine (ANE) with CPU assistance. GPU with CPU assistance, Core ML CPU and the original sherpa-onnx CPU are also available. Core ML decides which supported operations to run on the accelerator. Enrollment continues to use the original models so existing profiles stay usable.

The two models accept the same unmodified speech intervals used in review, up to ten seconds. The 400- and 1000-frame variants ignore padded time steps. Longer enrollment samples and unavailable acceleration paths use the original CPU runtime. An initial Core ML load can take longer than subsequent runs. The original ONNX files must stay installed.

### Converting an existing model installation

After downloading the two voice review models, run the following in the source checkout on Apple silicon. Conversion reads the two pinned ONNX weights only. It makes no network requests and leaves both original weights and the voice directory intact. The Python dependencies below are required only for conversion.

```sh
uv venv --python 3.12 .build/turn-conversion
uv pip install --python .build/turn-conversion/bin/python coremltools==9.0 numpy==2.3.5 onnx==1.23.2 protobuf==6.33.6
.build/turn-conversion/bin/python scripts/convert-turn-models.py
```

The script creates `CoreML-v1` beside the installed voice review weights and refuses to overwrite an existing directory. Reopen Settings to see the processor menu. Deleting the review models removes their acceleration files too. Model packages are never bundled into the application or committed to the repository.

## When a request fails

Voxwing saves each fully validated clip locally. If a clip fails, other clips can finish. Access, quota and rate errors stop new dispatches. Cancel stops queued work and clears the preview. Completed clips survive cancellation and reopening the app.

Choose **Retry unfinished clips** in the meeting to reuse completed clips. You can split eligible failed clips into shorter requests or retry at the original length. A retry can incur charges. The recording, model, endpoint and reference voices must still match. A successful retry finishes transcription only. For edited recordings it resumes the interrupted part. Run the workflow again for remaining parts or a new summary.

Open **More → AI request details** to see timing, status and usage when available. The first response and the first text can be far apart. Voxwing only shows reasoning when the provider signals it. Waiting alone cannot identify a timeout or time spent reasoning. Output tokens already include reasoning tokens.

When macOS provides network metrics, **Upload** measures sending the HTTP request. **Wait after upload** measures time from the end of that transfer to the first response byte. It includes network transit, queueing and server work. First response, first reasoning event and first text all use the same request start as their origin.

For OpenAI, check the request ID and any error code and redacted message on the relevant clip. An HTTP 200 stream can still report a failure. The ID comes from the `x-request-id` header or an explicit `request_id` in the error. Missing fields and older receipts can show **Not recorded**. The copy button copies that request's diagnostic details. Review them before sharing, since error messages may include parts of your input.

- **No eligible models** can mean the server omits capabilities. Check the API type, account and model ID. For Codex and Ollama, the catalog must confirm audio support.
- **Unreadable recap** means the model didn't produce usable structured output. Try a model that follows JSON instructions or use local excerpts.
- **Unsupported format** often means the chat model accepts text only or the speech model cannot return the requested timing format. Try transcript-only summarization or plain speech output.
- **Timeout or backlog** leaves the saved recording available. Check the connection and limits before choosing **Transcribe** again. Voxwing never silently switches providers.

[Back to Voxwing](../README.md) · [Data handling](privacy.md)
