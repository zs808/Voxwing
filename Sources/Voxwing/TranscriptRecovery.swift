import FinchEngine
import SwiftUI

extension Workspace {
    /// Explicit retries send only unfinished ranges. Do not run extra cloud
    /// analysis or silently fall back to a full pass if inputs have changed.
    func resumeTranscription(_ source: Meeting, pending: PendingTranscription, shorten: Bool) {
        let id = source.id
        guard !demo, !screenLocked, let vault, source.state != .recording, !source.tracks.isEmpty,
              meeting(id) == source, !dirty.contains(id), jobs[id] == nil,
              let writer = Writer(rawValue: pending.provider.rawValue),
              !source.localOnly || writer.isLocal else { report(WorkflowError.edited); return }
        let settings = preferences
        run(id, String(localized: "Checking saved transcription progress")) { [self] in
            var options = settings.forWorkflow(settings.workflow.file(for: source))
            options.writer = writer
            options.compressAudio = pending.kbps != nil
            if let rate = pending.kbps { options.compressionKbps = rate }
            try Task.checkCancellation()
            guard !screenLocked, meeting(id) == source else { throw WorkflowError.edited }
            let roster = source.matchingContacts(knownVoices)
            let references = pending.references.compactMap { id in roster.first { $0.id == id } }
            if !pending.references.isEmpty {
                guard !voiceStorageError, preferences.matchVoices, references.count == pending.references.count,
                      !source.localOnly else { throw TranscriptRecoveryError.changed }
                referenceJobs.insert(id)
            }
            defer { referenceJobs.remove(id) }
            let choice = CaptureChoice(mode: .after, writer: writer, confirmed: true, referenceIDs: Set(pending.references))
            guard let engine = try choice.plan(in: options, localOnly: source.localOnly, contacts: references)?.engine
            else { throw TranscriptRecoveryError.changed }
            let input = try pending.pieceIndex.map { try transcriptionSlice(source, index: $0) } ?? source
            let preview = engine.supportsTranscriptPreview && pending.pieceIndex == nil
                ? startPreview(source, names: references.map(\.name), labels: pending.labels) : nil
            let raw = try await engine.transcribe(input, vault: vault, clipSize: pending.clipSize,
                enhanced: pending.enhanced, labelSpeakers: pending.labels, continuePairs: pending.paired,
                checkpointOwner: id, pieceIndex: pending.pieceIndex, resuming: pending.id, shortenFailed: shorten,
                preview: preview, progress: progress(id))
            try Task.checkCancellation()
            guard !screenLocked, let current = meeting(id), current == source, !dirty.contains(id) else { throw WorkflowError.edited }
            if let index = pending.pieceIndex {
                let updated = try commitPiece(raw, slice: input, source: source, index: index)
                if let remaining = updated.recordingEdit?.pieces.count(where: \.needsText), remaining > 0 {
                    notify(String(format: String(localized: "Recovered this part. Use Identify speakers for the remaining %@ parts."), "\(remaining)"))
                    return
                }
            } else {
                let draft = try await refineModelDraft(source, draft: raw, settings: options, cues: [],
                                                       separate: pending.labels && options.matchVoices && preferences.matchVoices && installed.contains(.speakers))
                try Task.checkCancellation()
                guard !screenLocked, meeting(id) == source, !dirty.contains(id) else { throw WorkflowError.edited }
                updateTranscript(id, draft, replacing: !source.utterances.isEmpty || !source.recap.isEmpty,
                                 createExcerpt: options.workflow.file(for: source).summarize && preferences.workflow.file(for: source).summarize)
                guard !dirty.contains(id) else { throw WorkflowError.unsaved }
                try await compressTracks(id, settings: options)
            }
            if try await classifyBackgroundNoise(id, settings: options) > 0, pending.pieceIndex == nil,
               options.workflow.file(for: source).summarize, preferences.workflow.file(for: source).summarize,
               !source.utterances.isEmpty || !source.recap.isEmpty {
                change(id) { $0.recap = LocalExtract.recap(for: $0) }
            }
            notify(String(localized: "Transcript updated"))
        }
    }
}

struct ResumeTranscriptBar: View {
    let app: Workspace
    let note: Meeting
    @State private var pending: PendingTranscription?
    @State private var confirming = false
    @State private var discard = false
    @State private var unreadable = false

    var body: some View {
        VStack(spacing: 0) {
            if pending != nil || unreadable {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                    if let pending {
                        Text(String(format: String(localized: "%@ of %@ clips saved"), "\(pending.completed)", "\(pending.total)"))
                            .monospacedDigit()
                    } else {
                        Text(String(localized: "Cannot read saved progress."))
                    }
                    Spacer(minLength: 4)
                    Button(String(localized: "Details")) { app.sheet = .requestDetails(note.id) }.buttonStyle(.link)
                    if let pending {
                        Button(pending.completed == pending.total ? String(localized: "Finish transcription…")
                               : String(localized: "Retry unfinished clips…")) { confirming = true }
                            .disabled(note.localOnly && !pending.provider.isLocal)
                    }
                    SmallAction(title: String(localized: "Discard saved progress"), symbol: "xmark") { discard = true }
                }.font(.callout).padding(10).background(.orange.opacity(0.09), in: .rect(cornerRadius: 10)).padding(.bottom, 10)
            }
        }
        .task(id: note.id) {
            guard let vault = app.vault, !app.screenLocked else { return }
            do {
                let result = try await PendingTranscription.load(note.id, vault: vault)
                if !Task.isCancelled { pending = result }
            } catch { if !Task.isCancelled { unreadable = true } }
        }
        .confirmationDialog(String(localized: "Resume transcription?"), isPresented: $confirming,
                            titleVisibility: .visible, presenting: pending) { item in
            if item.canShorten {
                Button(String(localized: "Split failed clips and retry")) {
                    app.resumeTranscription(note, pending: item, shorten: true)
                }
            }
            Button(item.completed == item.total ? String(localized: "Finish transcription") :
                   String(localized: "Retry at original length")) {
                app.resumeTranscription(note, pending: item, shorten: false)
            }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: { item in
            Text(disclosure(item))
        }
        .confirmationDialog(String(localized: "Discard saved progress?"), isPresented: $discard, titleVisibility: .visible) {
            Button(String(localized: "Discard saved progress"), role: .destructive) {
                guard let vault = app.vault, app.busy[note.id] == nil else { return }
                do {
                    try PendingTranscription.discard(note.id, vault: vault)
                    pending = nil
                    unreadable = false
                } catch { app.report(error) }
            }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: {
            Text(String(localized: "Only the temporary clips are discarded. Your recording and saved transcript stay intact."))
        }
    }

    private func disclosure(_ item: PendingTranscription) -> String {
        let provider = Writer(rawValue: item.provider.rawValue)?.title ?? item.provider.rawValue
        var parts: [String] = []
        if item.completed < item.total {
            parts.append(String(format: String(localized: "Only unfinished audio will be sent to %@. Usage charges may apply."), provider))
            if !item.references.isEmpty {
                parts.append(String(format: String(localized: "Includes the same %@ voice references."), "\(item.references.count)"))
            }
        } else { parts.append(String(localized: "All clips are saved. No new model requests are needed.")) }
        if item.pieceIndex == nil && (!note.utterances.isEmpty || !note.recap.isEmpty) {
            parts.append(String(localized: "On success, keep your current version and open the new transcript."))
        }
        return parts.joined(separator: " ")
    }
}
