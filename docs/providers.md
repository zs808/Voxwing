# Providers and audio

Choose **Settings → Intelligence**. The first selection is **Local excerpts**, which works on any transcript without an account or model. Changing the provider sets a preference. Starting a recording still defaults to **On this Mac**. Voxwing never pulls an Ollama model or starts a model server.

## Choose a recording workflow

| Processing choice | During the call | After you stop |
|---|---|---|
| On this Mac | Save the selected tracks. Use Apple Speech for live captions if enabled and available. | Transcribe with available local speech assets. Automatic summaries use the configured local option or local excerpts. |
| Live model captions + recap | Send short audio clips (MP3 for Codex when enabled and available, otherwise WAV) from each selected track to the chosen provider as speech arrives. | Finish queued clips, optionally send the tracks again for a full pass, then summarize the transcript. |
| Send audio after recording + recap | Save the tracks locally. Apple Speech can show captions if available. | Send each track in clips, then send the resulting transcript for a recap. |
| Local transcript + model recap | Keep audio here. This choice requires an available local speech engine. | Send the transcript with speaker codes for the recap. |

In the recording sheet, the provider choice applies to one recording. Cloud modes require a second checkbox. **Stop provider requests** keeps local recording running. No setting can retract a completed upload. Calendar reminders and the recording allowlist alone never authorize cloud processing.

**Run workflow** on a saved recording starts one job with the provider shown on the button. For countdown recordings, a separate **Process automatic calls** switch in **Settings → Workflow → After recording** authorizes the selected provider for the current eligible apps. The switch is off by default. These two workflows exclude personal notes and voice contact samples.

Live model captions arrive in batches. Voxwing looks for a quiet boundary after about eight seconds and normally closes the clip by fifteen seconds. Network time comes on top of that. It skips silent batches and stops delivery if requests fall too far behind. The saved tracks remain available for a later full transcription. A second pass uses more quota.

## Start with an existing local server

### Ollama

1. Start the server you already use. Check `ollama list` for installed models.
2. Select **Ollama**. The default root is `http://127.0.0.1:11434`.
3. Choose **Load models**, then select an installed chat model. A waveform indicates advertised audio input.
4. Open an example meeting and choose **Summarize**. For a text-only model, leave **Include audio with the transcript** off.

Voxwing checks `/api/tags` and `/api/show`, excludes remote models and uses the `:local` selector on `/api/chat`. Older servers without local selection or capability metadata may reject a request. Native audio uses WAV clips of up to 30 seconds.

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

In **Settings → Intelligence → Recording transcription**, Codex offers clips of up to 15 minutes with LAME and compression enabled in the applicable workflow. If either is unavailable, a 15-minute selection uses 5-minute clips. If the encoder fails or the provider rejects the length, choose shorter clips and retry. Voxwing does not replay completed requests automatically.

**Continue in pairs** is off by default. Each pair sends consecutive clips in order in one temporary conversation. With 15-minute clips this gives 30 minutes of context across two requests. Each clip keeps its own clock. The second turn can reuse the first turn’s letter labels, or introduce new labels for uncertain voices. A new pair or track starts a fresh conversation. An odd final clip runs alone. Continuity can cost extra tokens and can still cause incorrect assignments. Confirm matches before using speaker names. Live captions and recap requests use their own processing paths.

Saved recordings and post-call transcription with compatible audio models through Codex or OpenAI Responses can process up to five clips concurrently. Codex and OpenAI API requests share five slots across the app, including recaps and live requests. Quota and rate limits still apply. Cancelling stops queued work and discards the temporary preview. Requests already sent may still count toward usage.

During live model captioning, Voxwing defers local speaker analysis until recording stops. In **Auto**, unresolved labels can trigger local clustering when the speaker model is available. **Audio model** compares eligible labels using short samples. Only an explicitly confirmed full pass sends the tracks to the provider again. Late or failed captions can leave gaps, so review the transcript before deleting audio.

The CLI manages its own sign-in. Voxwing uses its stdio app-server with an ephemeral, read-only session, no execution environments and no approved tools. It checks the binary signature and session properties and stops if isolation cannot be verified. Codex calls use your ChatGPT allowance. This integration depends on experimental app-server fields and macOS `sandbox-exec`. CLI changes can require a Voxwing update. The tested CLI version is `0.177.4`.

### OpenAI API

The single-recording import sheet reads the OpenAI settings independently of the default provider. It defaults to `gpt-6.3-astra` with Responses and xhigh reasoning. With compression enabled, this path uses MP3 clips when available and falls back to WAV. Responses streaming previews are provisional until completion. A truncated stream fails without resending the clip. The recap reuses the transcript. The app never switches to Codex automatically when the API key fails or credits run out.

Use a project key from the organization holding the [API credits](https://help.openai.com/en/articles/8264644-setting-up-and-managing-prepaid-api-billing). The app does not know the remaining grant balance or enforce a spending cap. Paid credits may be used after a grant is exhausted. The app does not change data-sharing or billing settings.

Select **OpenAI API**, save your key and choose **Responses** for `gpt-6.3-astra` if available. Use **Chat Completions** for models that accept nested `input_audio` parts. For a separate transcription service, enable **Use a separate transcription model**, enter `gpt-transcribe` and select **Text**. The main model can then be text-only. Check [audio input](https://developers.openai.com/api/docs/guides/audio/) and [transcription formats](https://developers.openai.com/api/docs/guides/speech-to-text/) for your model.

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

**Text** gives a plain result the start time of its clip, with clips up to 30 seconds. **Timestamps** requests `verbose_json`. **Speaker labels** asks for `diarized_json` with automatic chunking on compatible servers, or `verbose_json` with `diarize` on OpenRouter. Select only formats supported by the model. A provider returning only text cannot supply precise times or speaker boundaries.

Other saved audio requests use clips from 30 to 300 seconds. Reduce the length for smaller context windows or upload limits. Voxwing normalizes recordings to 16 kHz mono PCM per track. Anonymous speaker labels are scoped to a single conversation. You can merge them manually or use local speaker separation across the track.

## When a request fails

- **No eligible models** can mean the server omits capabilities. Check the API type, account and model ID. For Codex and Ollama, the catalog must confirm audio support.
- **Unreadable recap** means the model didn't produce usable structured output. Try a model that follows JSON instructions or use local excerpts.
- **Unsupported format** often means the chat model accepts text only or the speech model cannot return the requested timing format. Try transcript-only summarization or plain speech output.
- **Timeout or backlog** leaves the saved recording available. Check the connection and limits before choosing **Transcribe** again. Voxwing never silently switches providers.

[Back to Voxwing](../README.md) · [Data handling](privacy.md)
