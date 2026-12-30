# Using Voxwing

Start with **Help → Show Example Meeting**. It contains a fictional review you can edit, search and delete. You can also paste this into **File → Import Transcript**.

```text
[00:04] Jules: We agreed to invite the first 50 testers on Friday.
[00:12] Maya: I'll fix the sign-in crash on Thursday.
[00:17] Jules: Who will monitor the weekend reports?
```

Open **Summary** and click **00:12** beside Maya's task. The transcript opens at her line. A text import has no recording to play.

## Organize the meeting list

Use **AI organize** beside the meeting filter. Select a provider and choose **Organize now**. Search or filter first to limit the scope. The model assigns both a business project and a meeting type in one run. Switch between **Date**, **Project** and **Type** without another request. Each group shows the newest meetings first. New meetings appear under **Unclassified** until organized.

The request uses titles and short summary overviews. Private meetings, local excerpts and edited overviews stay off cloud providers. Voxwing excludes personal notes and fields generated using them, skips busy meetings and keeps manual classifications. Long lists may require multiple requests. Results are saved together in the encrypted library only when the run succeeds.

Right-click a meeting and choose **Edit meeting groups** to correct its project or type. **Clear classification** makes it eligible for AI organization again. Choose **Undo AI organization** in the sidebar filter menu to restore the previous layout. Your recordings, transcripts, titles and tags stay intact.

## Import a transcript without audio

Choose **Import transcript** on the home page or press **Command-Shift-V**. Paste the text or choose a UTF-8 text, Markdown, SRT or WebVTT file. Check the title, meeting date, turn count and speaker labels. The date defaults to today. Turn off **Generate a summary on this Mac** to open the transcript directly. You can use **Summarize** later to choose a model.

For transcripts copied from a conferencing app, keep the speaker, clock time and speech on consecutive lines.

~~~text
Maya
09:20:00
I’ll share the proposal.
Jules
09:20:18
We can review it this afternoon.
~~~

The speaker and clock time can also share a line. A speaker label identifies the same person throughout the import. Several lines of speech can belong to one turn. The displayed times follow the original clock, including across midnight. The timeline starts at the first turn. Its span ends at the last known start time because this format does not specify when speech ends. Plain text export keeps the clock times. Subtitle export uses elapsed time.

## Detect a call

Choose **Get started** on the welcome screen. Leave **Offer to record when a call starts** on if you want a prompt. To stay in the menu bar, close the library window. Quit Voxwing to stop monitoring. **Settings → General** offers launch at login and optional global shortcuts.

Voxwing reads Core Audio activity about once a second. It offers to record when the same app uses audio input and output for about three seconds. Recognized apps include Zoom, Teams, FaceTime, Webex, Slack, Discord and common browsers. This is a heuristic. A browser tab testing a microphone can trigger it. A listen-only session or a call split between two apps can be missed.

Under **Settings → Recording** you can include unfamiliar apps, ignore selected bundle IDs or disable detection entirely. A followed call normally stops recording after about 15 seconds without simultaneous input and output. Disable automatic stop if the app often suspends its microphone.

**Record recognized calls after a countdown** is off by default. It requires separate confirmation and microphone authorization. It captures the recognized app and your microphone, shows a cancelable countdown and uses local processing by default. Use it only where you already have permission to record. A calendar reminder cannot start recording on its own.

**Settings → Recording → Automatic recording allowlist** lets you select Tencent Meeting, Feishu (Lark), DingTalk, WeCom or WeChat, choose another Mac app or enter its bundle ID. The five presets can trigger prompts without automatic recording. Custom entries are detected even when unfamiliar apps are disabled. Ignored apps take priority. An empty list allows no automatic recordings. Upgrades preserve the previous built-in list only for users who already enabled automatic recording. Changes do not stop a recording in progress.

Under **Settings → Workflow → After recording**, select a transcription provider and enable **Process automatic calls** for your current allowlist. The setting also follows the live provider when one is selected. Countdown recordings only connect to the provider after recording ends. Changing providers, changing the eligible apps or disabling detection turns the switch off. The **After recording** row in Recording settings shows the current destination.

## Run a saved recording through the workflow

Recaps are manual by default, including after upgrading. Review and name speakers in **Transcript**, then open **Summary → Summarize**. To opt back into automatic recaps, enable **Automatically generate recap** separately under **After recording** or **On import**. Turning it off before the recap step skips that step. An already submitted request must be cancelled separately.

Click **Run workflow** next to the meeting tabs. Recordings use **After recording** and imported files use **On import**. The button shows the provider when an enabled step can send data. Click it once to start. You can cancel from the progress row.

Saved transcripts are reused by default. **Full transcription** asks before replacing existing text or a summary. Restore the prior version from **More**. A new transcript is saved before speaker comparison and summarization so a later failure does not lose the text. The usual audio retention setting applies after successful transcription.

## Make a recording

1. Get everyone's agreement. Choose **Record** from the menu bar or the library.
2. Select the app, **In person** for the default microphone alone, or **All Mac audio** for other apps' output. With app or Mac audio you can disable your microphone. Whole-app capture can include other tabs. System-wide capture can include notifications and unrelated conversations.
3. Choose **On this Mac** or a [provider workflow](providers.md). Check **Private** to exclude cloud processing and local agents for this meeting. Confirm the recording and any cloud requests separately.
4. Allow the requested macOS permissions. Look for activity on each meter. Pause to leave a passage out, or mute the recorded microphone while keeping the other side. Neither control mutes your microphone in the call app.
5. Bookmark the last 30 seconds or type a timestamped bookmark in **Notes**. Choose **Stop** when finished. Keep the app open while it finishes transcribing and summarizing.

![Live recording with separate microphone and call levels in the fictional example](../assets/screenshot-macos-live.png)

Locking the Mac, switching users, sleeping or quitting stops capture. On return, open the saved meeting and use **Transcript → Transcribe** if processing was interrupted. If you see a warning, check the tracks before deleting anything. Recording uses approximately 115 MB per hour per track.

## Captions and speakers

In **Settings → Voices → Voice contacts**, choose **Set as me** beside your name. **Next steps → Assigned to me** immediately includes past and future tasks owned by that contact. A saved voice match still shows a question mark until confirmed. A confirmed name alone must uniquely identify the contact. An ordinary name suggestion or a mention in the task does not establish ownership. The dedicated call microphone still works without a profile.

Switch contacts or choose **Unset** to change the filter. This leaves original speakers, assignments and recordings intact. If a meeting has no matches or confirmed names, refresh its voice matches or name its speakers first.

- **Settings → Speech** shows which Apple Speech languages are ready. **Enable** can download an Apple language asset after confirmation. Enter names or uncommon terms one per line to help Apple Speech.
- **Speaker separation** and **Parakeet multilingual** are optional local models for completed recordings. Downloading and enabling are separate actions. Parakeet works on saved audio. Apple Speech or the live provider workflow supplies captions during recording.
- Local captions distinguish microphone and call audio. Model captions can also label speakers within a clip. A numbered voice reference can link a speaker across clips. Anonymous labels start over with each clip.
- Click a colored speaker in the summary, transcript or task list. Play a sample when audio is available. Type a name, choose a previous spelling or review a suggested name and its evidence. **Same person as** merges two labels throughout this meeting.
- If one line belongs to someone else, use its pencil and choose a different or new speaker. This updates task ownership linked to that line. Review the summary wording afterward.
- With permission, choose **Remember this voice on this Mac** to save a profile for later suggestions. After reopening a meeting, **Prepare voice from saved audio** can recompute it locally when speaker separation is on. A usable profile needs at least three seconds of solo speech from a consistent speaker. Forget it in **Settings → Voices**.
- Choose **New contact** or add a sample to an existing contact. **Settings → Voices → Voice contacts** lets you search or edit names and departments, remove a reference recording, or forget a profile. On a saved meeting with audio, choose **More → Match saved voices again** to refresh local suggestions without changing the transcript or confirmed names. This requires the speaker model and saved voice suggestions.
- To let the selected Codex model compare voices, listen to a clear excerpt and get permission to save its first three to six seconds. The option requires LAME and an eligible excerpt from a meeting that allows external processing. Select the contacts again for each import or recording. Each relevant request includes the selected audio. See [privacy](privacy.md).

### Check a speaker group by listening

After naming at least two speakers, open **Transcript → Review groups**. This runs on demand on this Mac. It needs speaker recognition and voice review installed, but no saved voice contacts. Voxwing looks for 2.5–4 seconds of clear solo speech and compares each eligible excerpt with an example from each named group. It skips protected turns, noise, mixed groups and the separate call microphone.

**Priority** shows turns where both local models strongly favor the same other group. Listen to the original example **A**, the turn **B**, and the possible match **C**. Use **A → B** and **C → B** for direct comparisons. **Spot checks** offers a random matching turn per eligible group. Some turns cannot be checked, and any example may be wrong.

**Save & rematch** first saves your decisions, then compares eligible turns across the meeting on this Mac. **Same speaker** and **Assign turn to … (C)** use only the excerpt you heard as evidence. The latter reassigns the whole turn. **Different speaker** rules against the original speaker for similar clips without assigning anyone else. **Overlap**, **Rapid exchange** and **Unclear audio** retain the text and do not become samples. These four flags leave the label in the transcript. When you request a summary, the model gets the flag and words in place of the unreliable speaker code.

Both voice models must agree before another turn moves. Confirmed examples and manual corrections are protected. Cancel to keep your decisions without applying automatic changes. Select **Auto-corrected** or **Uncertain** in Transcript to inspect results, including flagged turns. **Undo review & rematch** reverses the batch and its automatic changes together, using the same previous-version slot as regrouping. Original recordings and voice contacts stay unchanged. Linked action owners can follow corrections, but the summary text is regenerated only on request.

### Find a speaker within one recording

Open a speaker above the transcript or next to a turn. Enable **Check the entire meeting with all selected voices**. Listen to the excerpts and save only those you recognize. Use **Assign selected samples to** to identify the voice as an existing speaker. Only the checked excerpts get that assignment immediately. You can also edit a single turn, choose the right speaker and enable **Add this sample and check all speakers in this meeting**. One participant is enough. Install the local CAM++ and ERes2NetV2 models under **Settings → Voices**.

**More → Regroup by voice → This meeting** lets you select several speakers or remove their samples. Pick at least 1.5 seconds of solo speech per sample. Each time you add a voice, Voxwing compares eligible turns throughout the recording against everyone selected for this meeting. This includes named groups and the groups that supplied the samples. A turn can move in either direction when both models confidently agree.

Confirmed examples and manually edited turns stay in place. Voxwing skips noise, overlapping speech, the dedicated local speaker and turns with less than 0.8 seconds of usable solo audio. Short turns under 1.5 seconds need stronger evidence. Use **Restore previous version** in the transcript to undo the last automatic changes and keep your selected samples. Removing a sample alone keeps previous matches.

Only selected turn IDs are saved with the meeting. The feature cache is local to the open meeting and cleared on navigation or lock. Automatically matched turns do not become samples. This mode does not add anything to voice contacts or send audio to a provider.

### Keep turns from several people in one group

If the same speaker label covers several voices, click the label and choose **Mark as mixed group**. You can also right-click a transcript turn to mark its group. Select **Mixed** to review these turns, use the pencil to identify a single speaker, or choose **Unmark mixed group** to restore the original label.

Mixed turns remain in the transcript. The next AI recap uses the surrounding discussion to infer speakers and task owners. Review important assignments against their citations. These inferences never rename a speaker or train a voice profile. Saved voice samples for that group are paused until you restore the label. **Mark as noise** excludes the group's words from text recaps instead.

### Short turns

In recordings, **Short turn** applies when a reply lasts less than 1.5 seconds and contains at most two letters or digits. Each Chinese character counts as one. Spaces, punctuation and the placeholder “[听不清]” do not count. For example, a 0.9-second “供应商” keeps its speaker label.

The same label applies at any duration when the entire line consists of “哦”, “嗯”, “是的”, “好”, “[听不清]” or a combination of them. Punctuation and repetition are allowed. “好，我来跟进” keeps its speaker label. Manual confirmations, your dedicated microphone channel and strong independent voice matches retain their attribution. Mixed and noise labels keep their existing behavior.

The transcript keeps these replies in chronological order. Select **Short turns** to see just these lines, or click a reply's label to assign a speaker. The count shows turns, not people. AI recaps use surrounding dialogue to interpret each reply and retain its citation. This does not rename anyone or add voice samples.

### Filter quiet background noise

**Settings → Workflow → After recording** and **On import** each have a **Mark quiet background noise** switch, enabled by default. Run **More → Detect background noise** on an existing recording to scan locally without sending audio or transcribing again.

Voxwing checks unnamed groups with at most two turns, six seconds and 16 characters in total. Every turn must be quiet even in its loudest 100 ms window (at most −40 dBFS and at least 18 dB below typical speech on the same original track). At least three reference turns are required. These thresholds are heuristics. A soft-spoken participant can also meet them.

Listen in **Noise** and choose **Restore as speaker** to exempt the group from later scans of that transcript. Existing recaps, recordings, transcript text and saved voices stay intact. Future text recaps omit marked noise. A new full transcription can assign different speaker IDs.

### Import a recording

Choose **Import files** (Command-O) or drop one audio or video file into the library. **Settings → Workflow → On import** sets the defaults. Multiple files, text and subtitles import locally. Single recordings can use **On this Mac**, **Codex** or **OpenAI API**. Select optional voice references only for Codex. For cloud transcription, choose **Skip merging**, **Local voice clustering** or **Audio model**. The last option sends short audio samples in additional requests to the selected provider and requires an audio-capable main model. You can use a separate model for the recap.

For API billing, select **OpenAI API** and save your project key to Keychain. To send only text to the API, choose **Use OpenAI API for the recap only** with Codex or an available local speech engine. Changing the route clears confirmation. Review the models and confirm for this file only. See [provider settings](providers.md#openai-api).

For compatible audio models through Codex or OpenAI Responses, **Transcript** shows timed phrases as they arrive. Click a timestamp to listen. Gaps can fill in later as other clips finish. Each preview speaker number is local to its clip. The final transcript can change wording and speaker labels.

For a saved recording with audio, choose **More → Align speakers across clips…**. Pick **Local voice clustering** to analyze the full recording on your Mac, or **Audio model** to compare short audio samples through Codex or the OpenAI API. Confirm each cloud request for that meeting. Only the selected method runs. Cancellation, failure and uncertain matches never trigger the other method.

Leave **Participants** empty for automatic detection. A number limits local clustering or adds a hint to the model request for this merge only. Uncertain or conflicting labels may remain separate. Voxwing skips named, suggested and manually edited groups. It keeps the transcript text, timing, citations and summary and updates speaker references. **Transcript** shows the change in label count, the number of reassigned turns and a link to the first change. Numbers stay stable, so gaps are normal. A successful merge uses the single previous-transcript slot. Choose **Restore Previous Transcript and Summary** before trying a different method on the same original transcript.

Voxwing shows the elapsed time for the comparison, including preparation and waiting. A single batch shows its sample count. For larger recordings, the checked count advances only after each batch passes validation. The provider may omit the reasoning event, in which case the waiting message stays visible until output arrives.

After a successful model merge, **Transcript** shows the number of groups that passed the checks, uncertain labels, conflicting labels and skipped labels. These add up to the remaining label count. Unresolved labels can belong to the same person. Older merges only have before and after totals. The encrypted undo copy stores aggregate counts without any voice samples or provider responses.

**Local excerpts** uses keywords and quotes, with a sample of up to eight questions. To analyze a saved transcript with a model, choose **Summarize**, pick your provider and leave audio and personal notes off. The summary uses the existing text and remains separate from transcription. Model-generated decisions, actions, risks and open questions can link back to the original lines.

The speaker sheet shows whether a name came from a model reference or a local match. Local cosine similarity measures closeness between voice vectors. It does not express a probability of correct identification. When the two sources suggest conflicting names, Voxwing leaves the speaker for review.

A name alone does not enroll anyone. Voice suggestions can be wrong, especially with crosstalk or poor audio. Check the original words. A clock beside a summary item links to the transcript line the model cited. It does not certify that the interpretation is correct.

## Calendar and name hints

Enable calendar access in **Settings → Recording** for events in the next 24 hours, titles, attendee names and optional one-minute reminders. The app reads events and offers **Join** for recognized meeting links. It never writes to the calendar. Check the selected event when two meetings overlap.

A question addressed to a unique invitee just before a reply can suggest a name. Optional Accessibility access lets Voxwing look for active-speaker labels in the foreground call window of supported Zoom, Teams, FaceTime and Webex apps. Browser pages are excluded. Both features can be left off.

## Review and export

Use **Summarize** to select a summary style, provider and optional notes. The default local excerpts use simple phrase matching and can miss commitments, especially across languages. Use a configured model for a written recap. Double-check names, dates, decisions and action owners.

In **Summarize meeting**, edit **Meeting title** or check **Let the model title it**. The new title is applied with the completed summary. A title edited separately while the summary is running takes precedence. If the model returns no usable title, Voxwing keeps the current one. Local excerpts support manual editing only.

Enable **Automatically title new meetings** in **Settings → Intelligence → Summaries** to let the recap model replace file names or default recording titles. This is off by default. Existing titles without a known source, custom titles and calendar titles are preserved unless you explicitly choose to replace one. The original audio file keeps its name.

Model summaries default to **Freeform**. Choose **Meeting** for outcomes, commitments and handoffs, or **Project review** for scope, requirements, acceptance criteria and delivery risks. Every style checks for decisions, actions, unanswered questions, highlights and risks. Empty categories are fine. The model can still miss evidence or misattribute a statement. Check the linked transcript before acting on assignments.

Open **Settings → Intelligence → Summaries → Manage templates…** to inspect a prompt, edit it, restore the original, or duplicate a style under a new name. **New template** starts a blank personal prompt. Set a default for future model summaries or pick a different style once in **Summarize**. Save commits the entire draft to your encrypted settings. Cancel discards pending edits. Deleting a personal default returns the selection to **Freeform**. The original **Custom** entry retains your previous instructions. Only the selected focus is used, up to 1,200 characters, along with common evidence, formatting and language rules. This does not change local excerpts or regenerate existing summaries.

An owner badge identifies who will act. An inline mention can identify a reviewer or recipient. Speaker links follow later name changes. Voxwing uses supplied speaker codes and can link an explicitly marked name locally when unique and supported by the transcript. It does not append your voice directory or an extra list of names to recap requests.

Without audio, Voxwing tries to send the entire transcript and any included notes together. When the model advertises a context window, Voxwing estimates the input size and reserves room for instructions and the reply. If the window is unknown, Voxwing tries the full text first. An explicit context or request size rejection splits the remaining input into smaller sections. Completed sections are reused. Audio requests still follow **Audio per request**.

When sections are needed, the model summarizes them in the selected style and combines them. If the section summaries exceed the available context, Freeform uses excerpts from across the meeting for the overview and keeps the individual items and citations from the sections.

For a longer recording, select **Codex** under **Intelligence** and set **Audio per request** under **Recording transcription**. The default is 5 minutes. With compression enabled, try 15 minutes to reduce the number of independent speaker lists. Turn on **Continue in pairs** to carry context across adjacent clips. Up to five pairs can run at once. Review speaker labels across pairs before merging.

**Ask** searches one record. **Ask Voxwing** searches a selected group. Local excerpts return matching passages. A model can write an answer. Click a linked timestamp to inspect its exact line. Missing or ambiguous timestamps remain plain text. Answers stay in memory for the session.

The meeting menu offers **Restore Previous Summary** and **Restore Previous Transcript and Summary** when a prior version exists. Export before running several replacement passes. Click **Share** to copy or save content. JSON excludes voice profiles, earlier versions, invitee lists and unconfirmed name hints. Exported files and the clipboard are unencrypted.

## Keyboard shortcuts

| Action | While using Voxwing | Global, when enabled |
|---|---|---|
| Open the library | Click the bird in the menu bar | Control-Option-V |
| Set up a recording | Command-Shift-R | Control-Option-R also stops a recording |
| Pause or resume | Command-Shift-P | Control-Option-P |
| Bookmark the last 30 seconds | Command-Shift-B | Control-Option-B |
| Mute or unmute the recorded mic | Recording menu | Control-Option-M |
| New note | Command-N | |
| Import files | Command-O | |
| Import transcript | Command-Shift-V | |
| Settings | Command-comma | |

## Troubleshooting

| Symptom | What to check |
|---|---|
| No prompt | Finish setup. Check ignored apps and the input and output activity. Start manually for listen-only calls. |
| App missing from the source picker | Start audio in that app, reopen the picker and check again. If a selected app disappears, Voxwing stops instead of widening capture. |
| Missing microphone or call audio | Check the default input and **System Settings → Privacy & Security → Microphone** and **Screen & System Audio Recording**. Restart the app if macOS asks. Check playback track mutes. |
| Echo or duplicate words | Use headphones. Try **Reduce duplicate words from speaker echo** for a later pass. |
| Recorded audio but no text | Check the speech language and available assets, or select an audio model under **Transcribe**. You can import UTF-8 transcripts up to 16 MB. |
| An imported movie fails | The file needs an audio track that AVFoundation can decode. Try a WAV, M4A, MP3 or MOV file. |
| The notebook will not open | Unlock your login Keychain. Preserve both the original library directory and the original key. Do not remove either to try to reset the app. |

[Back to Voxwing](../README.md) · [Data handling](privacy.md) · [Provider troubleshooting](providers.md)
