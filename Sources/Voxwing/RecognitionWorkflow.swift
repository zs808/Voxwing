import FinchEngine
import Foundation

struct VoiceAnswer {
    let clip: VoiceAudit.Clip
    let name: String
    let contact: UUID?
    let enroll: Bool
}

struct RecognitionRequest: Identifiable {
    let id = UUID()
    let note: Meeting
    let job: RecordingWorkflow
}

extension Workspace {
    func confirmRecognition(_ id: UUID) {
        guard case .confirmRecognition(let request) = sheet, request.id == id else { return }
        sheet = nil
        guard !voiceStorageError, installed.contains(.speakers), installed.contains(.turnReview),
              jobs[request.note.id] == nil else { return }
        // runWorkflow revalidates both the recording and the provider snapshot.
        runWorkflow(request.note, job: request.job)
    }

    func startRecognition(_ note: Meeting) {
        guard !screenLocked, !demo, !voiceStorageError, installed.contains(.speakers), installed.contains(.turnReview) else {
            notify(String(localized: "Install speaker recognition and voice review in Settings → Voice recognition → Recognition settings."), icon: "info.circle")
            return
        }
        if note.utterances.isEmpty || note.recordingEdit?.pieces.contains(where: \.needsText) == true {
            let job = RecordingWorkflow(note, settings: preferences, identification: true)
            if !job.transcribe || job.replace {
                sheet = .transcribe(note.id)
                return
            }
            if job.provider == .device {
                runWorkflow(note, job: job)
            } else {
                sheet = .confirmRecognition(RecognitionRequest(note: note, job: job))
            }
            return
        }
        run(note.id, String(localized: "Identify speakers")) { [self] in
            try await recognize(note, answers: [], show: true)
        }
    }

    func finishVoices(_ id: UUID, settings: Preferences) async throws {
        guard settings.matchVoices, preferences.matchVoices else { return }
        if let note = meeting(id), !note.utterances.isEmpty, !note.tracks.isEmpty,
           !demo, !voiceStorageError,
           installed.contains(.speakers), installed.contains(.turnReview) {
            try await recognize(note, answers: [], show: false, detectNoise: settings.detectsNoise(for: note))
        } else {
            try await matchRemainingVoices(id, settings: settings)
            try await classifyBackgroundNoise(id, settings: settings)
        }
    }

    func recognize(_ original: Meeting, answers: [VoiceAnswer], show: Bool, detectNoise: Bool = true) async throws {
        guard let vault, !screenLocked, !voiceStorageError, original.state != .recording,
              meeting(original.id) == original else { throw WorkflowError.edited }
        let contacts = knownVoices
        let enhanced = preferences.workflow.voicesEnhanced
        var draft = original
        try draft.beginVersion(.voices)
        var rows: [EnrollmentRow] = []
        for answer in answers {
            let clip = answer.clip
            guard let i = draft.utterances.firstIndex(where: { $0.id == clip.id }),
                  draft.utterances[i].start <= clip.range.lowerBound, clip.range.upperBound <= draft.utterances[i].end,
                  !answer.name.trimmed.isEmpty else { throw WorkflowError.edited }
            let destination: String
            let existing = draft.speakers.filter { speaker in
                guard speaker.isIndividual else { return false }
                if let link = speaker.confirmedVoiceID { return link == answer.contact }
                return speaker.name == answer.name && contacts.count(where: { $0.name == answer.name }) <= 1
            }
            if let speaker = existing.first { destination = speaker.id }
            else {
                destination = draft.addSpeaker(name: answer.name)
                draft.rename(destination, to: answer.name, voiceID: answer.contact)
            }
            draft.reassign(clip.id, to: destination)
            let line = draft.utterances[i]
            draft.utterances[i].reviewExcerpt = (clip.range.lowerBound - line.start)..<(clip.range.upperBound - line.start)
            draft.meetingVoiceSamples = (draft.meetingVoiceSamples ?? []).union([clip.id])
            if answer.enroll, let speaker = draft.speaker(destination) {
                let excerpt = EnrollmentClip(id: clip.id, speaker: destination, track: clip.track, range: clip.range, text: line.text)
                if let j = rows.firstIndex(where: { $0.id == destination }) {
                    rows[j].clips.append(excerpt)
                    rows[j].selected.insert(clip.id)
                } else {
                    rows.append(EnrollmentRow(speaker: speaker, clips: [excerpt], selected: [clip.id], contact: answer.contact))
                }
            }
        }
        var updated = contacts
        if !rows.isEmpty {
            let batch = try await EnrollmentBatch.prepare(rows, note: draft, voices: voices, vault: vault,
                                                        enhanced: enhanced, saveReference: false, dual: true)
            for entry in batch.entries {
                var owner = entry.contact
                for (i, vector) in entry.vectors.enumerated() where entry.records.indices.contains(i) {
                    if let identity = updated.registerSample(vector, evidence: entry.records[i], reference: nil,
                                                            owner: owner, name: entry.name) { owner = identity }
                }
            }
        }
        let (next, result) = try await SpeakerRecognition.analyze(draft, vault: vault, directory: updated,
            personal: preferences.personalVoiceID, enhanced: enhanced, backend: preferences.voiceBackend,
            timelines: voiceSourceTimelines, fresh: Set(answers.map { $0.clip.id }), detectNoise: detectNoise, progress: progress(original.id))
        try Task.checkCancellation()
        guard !screenLocked, !voiceStorageError, contacts == knownVoices, meeting(original.id) == original,
              !dirty.contains(original.id), show || preferences.matchVoices else { throw WorkflowError.edited }
        if updated != contacts { try vault.saveVoices(updated) }
        do { try commitGrouping(next, replacing: original) }
        catch {
            if updated != contacts {
                do { try vault.saveVoices(contacts) } catch { voiceStorageError = true }
            }
            throw error
        }
        knownVoices = updated
        meetingVoiceCache = nil
        pendingRecognition[original.id] = (result, enhanced)
    }

    func presentRecognition(_ id: UUID) {
        if case .recognition(let active) = sheet, active == id { return }
        guard let (result, enhanced) = pendingRecognition.removeValue(forKey: id),
              !screenLocked, let current = meeting(id), selectedID == id,
              sheet == nil, session == nil else { return }
        clearAudit()
        recognition = result
        voiceAudit = VoiceAuditSession(source: current, report: .empty, enhanced: enhanced)
        sheet = .recognition(id)
    }

    func submitAnswers(_ source: Meeting, answers: [VoiceAnswer]) throws {
        guard jobs[source.id] == nil, !screenLocked, meeting(source.id) == source,
              !voiceStorageError, !dirty.contains(source.id) else { throw WorkflowError.edited }
        run(source.id, String(localized: "Identify speakers")) { [self] in
            try await recognize(source, answers: answers, show: true)
        }
    }
}
