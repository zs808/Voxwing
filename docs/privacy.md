# Where meeting data goes

Voxwing has no hosted notebook service, advertising or analytics. Each installation keeps its library on the Mac. You control capture, processing and sharing separately. Obtain permission for the way you plan to use the recording, including any external processing or voice enrollment.

## On this Mac

Open **Settings → Privacy → Show local files in Finder**. The default directory is `~/Library/Application Support/Voxwing/`.

| Data | Handling |
|---|---|
| Meetings | Each `Note.v1` is an AES-256-GCM document bound to its meeting ID. It contains the transcript, summary, edits, notes, speaker labels, bookmarks and any associated calendar title and invitees. One previous transcript and summary can be retained for undo. |
| Voice profiles | The encrypted `Voices.v1` holds names, optional departments, enrolled voice vectors and, with separate permission, one 3–6 second MP3 reference per contact. Intermediate vectors stay in memory. Deleting meeting audio leaves enrolled samples intact. In **Settings → Voices**, edit a contact to remove the reference or forget the entire profile. Labels in existing meetings remain. |
| Settings | Preferences, vocabulary, instructions and endpoint configuration are encrypted in `Settings.v1`. |
| Transcription progress | Encrypted `PendingTranscript.v1` holds validated clips, recording fingerprints and the settings needed to resume. Saving the finished transcript, discarding progress or removing audio clears it. A pending retry prevents deletion on successful transcription. Calendar-based retention still applies. |
| Request history | Encrypted `ModelRequests.v1` holds up to 200 recent request records per meeting, including clip times, provider, timing, status, error codes and reported usage. For OpenAI, it also stores the request ID and a redacted excerpt of the error message when available. Voxwing does not store the full response, request headers or audio in this history. Deleting the meeting removes both files. |
| Keys | The random notebook key and API keys are non-synchronizing login Keychain items. API keys are separated by provider and configured address. Codex handles its own sign-in. |
| Recordings | Microphone, system and imported tracks are separate **unencrypted** CAF (PCM) or M4A (AAC) files inside permission-restricted meeting folders. Audio processing can create temporary WAV and MP3 clips in private folders. Temporary files are cleaned up on normal completion. An abrupt exit may leave files behind. |
| Search and questions | The full-text index and question history are held in memory. Answers are cleared on quit. |
| Optional models | Locally installed Core ML assets live under `Models/` and use pinned revisions and checksums. macOS manages Apple language assets separately. |

Use FileVault and protect your backups. Directory permissions restrict other Mac accounts. Software running as your user may still access audio, exported files and clipboard content. Losing the notebook key can make encrypted records unreadable. A JSON or Markdown export is a readable copy, not a restorable encrypted library backup.

**Settings → Privacy → Delete audio** defaults to **Until I delete it**. You can choose deletion after successful transcription, one day, one week or 30 days. Changing retention can remove existing eligible audio immediately. Time-based cleanup runs while Voxwing is open and skips interrupted records. Live batches alone never qualify as a complete transcript. Review the result before deleting audio. Deletion disables playback, new transcription and voice preparation from that recording. It cannot remove exports, backups or copies already shared.

For new audio and video imports, the meeting date comes from the original file's creation time. If the volume supplies only a modification time, Voxwing uses that time. Day-based audio retention starts at import, so an older file gets the full retention period. Existing meeting dates and text transcript imports stay unchanged.

## Permissions and detection

Call detection checks Core Audio process activity. It needs no recording to compare input and output activity. Recording uses the selected app's audio processes, all other Mac audio, or the default microphone. Recording a browser can capture every audible tab. Calendar and Accessibility hints are optional. Calendar access can supply a meeting title, participant names and links. Accessibility hints are limited to supported foreground call apps.

Voxwing stops recording, pauses playback, cancels active analysis and disconnects agent clients when the session locks. A normal wake does not itself clear a screen lock.

## Provider requests

A meeting marked **Private** is excluded from cloud and agent requests. Local APIs still qualify as on-device options. A loopback address limits where Voxwing connects. You are responsible for checking whether the server logs requests, downloads weights or forwards content elsewhere.

| Action | Content sent to the selected provider |
|---|---|
| Load models | Provider credentials when required and catalog requests. OpenRouter's public lists require no key. No meeting content. |
| Transcribe | Clips of each selected audio track. Multimodal chat models also receive transcription instructions. |
| Live captions | Short clips from each selected track as speech arrives. Selecting a full pass sends that audio again after recording. |
| Optional Codex voice matching | Each applicable transcription request includes the selected numbered reference recordings, up to six. The audio contains audible words that may identify someone. Contact names, departments and local vectors are excluded from the matching request. Reference audio is excluded from recap requests. |
| Summarize | Transcript text with speaker codes and timestamps, language, and any explicitly selected template or custom instructions. Audio and personal notes can be included explicitly. Long meetings may require multiple calls, including a final synthesis of earlier answers. |
| Ask | Question, selected titles and dates, eligible summaries, speaker names and transcripts. Notes are optional. Summaries generated from personal notes are withheld when notes are excluded. Audio is excluded. |

Saving a reference does not select it for upload. Select contacts and confirm each import or recording separately. Changing the directory or turning off voice suggestions stops pending requests that use references. Local rematching uses the saved tracks on this Mac.

Only the Codex route can receive selected contact reference clips. OpenAI API imports send audio clips and the transcript to the API after confirmation. Choosing API for the recap only sends the transcript with speaker codes to the API. Spoken names can appear in the words themselves.

**More → Align speakers across clips…** defaults to **Local voice clustering**. It uses saved audio locally without retranscribing, enrolling anyone or contacting a provider. Private meetings allow only this method. Choosing **Audio model** and confirming sends up to 3.1 seconds of audible speech per eligible anonymous label to the chosen provider. Some samples repeat across batches to compare returning speakers. The merge requests omit transcript text, contact references, names and meeting details. Speech itself may contain sensitive information. During a cloud import, optional model alignment uses the transcription provider and incurs additional requests. Transcription and recap have their own payloads.

Speech and transcript content can contain names even when speakers are represented by codes. Manual edits to a summary become part of that summary. Check what is in your text before confirming. The separate speech endpoint and the main model can have different data policies.

No cloud provider is selected on first launch. Clicking **Run workflow** with a named provider authorizes that job for one saved recording. **Process automatic calls** is a separate opt-in scoped to the selected provider and eligible apps. It applies to future allowlisted calls that finish normally while the setting remains active. The enabled steps can send recording audio for transcription, short anonymous speech samples for model comparison and transcript text for summaries. Both workflows exclude private meetings from cloud requests and omit personal notes and saved voice references. Turning off the switch cancels active automatic provider jobs. The Codex CLI still uses a cloud service. OpenAI generation requests set `store` to false and OpenRouter requests routes that deny data collection. Those flags do not guarantee zero retention. The selected provider's rates, limits and policies apply. Stopping delivery or marking a meeting private can cancel pending work, but cannot undo requests already received.

A confirmed optional model installation contacts Apple or Hugging Face for the chosen assets. Checking local model availability does not install missing weights.

## Local agents

The [optional read-only bridge](agents.md) is off at launch. While enabled, processes running under your Mac account can query individually shared meetings or all completed, non-private meetings if you enable **Allow access to all meetings** for this launch. A client can send the returned text to another service or store a copy. Marking a meeting private revokes agent access and clears its sharing flag.

[Back to Voxwing](../README.md) · [Report a security issue](../SECURITY.md)
