import FinchEngine
import Foundation

struct VoiceAnswer {
    let clip: VoiceAudit.Clip
    let name: String
    let contact: UUID?
    let enroll: Bool
    var noise = false
    var useSample = true
    var additional: [VoiceAudit.Clip] = []
}

struct RecognitionRequest: Identifiable {
    let id = UUID()
    let note: Meeting
    let job: RecordingWorkflow
}

extension Workspace {
    func recognitionProgress(_ id: UUID) -> @Sendable (SpeakerRecognition.Phase) async -> Void {
        let job = jobIDs[id]
        return { [weak self] phase in
            await MainActor.run {
                guard let self, self.jobIDs[id] == job, self.jobs[id]?.isCancelled == false else { return }
                self.recognitionPhase[id] = phase
                self.busy[id] = phase.status
            }
        }
    }

    func confirmRecognition(_ id: UUID) {
        guard case .confirmRecognition(let request) = sheet, request.id == id else { return }
        sheet = nil
        guard !voiceStorageError, installed.contains(.speakers), installed.contains(.turnReview),
              jobs[request.note.id] == nil else { return }
        // runWorkflow revalidates both the recording and the provider snapshot.
        runWorkflow(request.note, job: request.job)
    }

    func startRecognition(_ note: Meeting, scope: SpeakerRecognition.Scope? = nil) {
        guard !screenLocked, !demo, !voiceStorageError, installed.contains(.speakers), installed.contains(.turnReview) else {
            notify(String(localized: "Install speaker recognition and voice review in Settings → Voice recognition → Recognition settings."), icon: "info.circle")
            return
        }
        if note.utterances.isEmpty || note.recordingEdit?.pieces.contains(where: \.needsText) == true {
            let job = RecordingWorkflow(note, settings: preferences, identification: true, scope: scope)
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
            try await recognize(note, answers: [], show: true, scope: scope)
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

    func recognize(_ original: Meeting, answers: [VoiceAnswer], show: Bool, detectNoise: Bool = true,
                   scope: SpeakerRecognition.Scope? = nil) async throws {
        guard let vault, !screenLocked, !voiceStorageError, original.state != .recording,
              meeting(original.id) == original else { throw WorkflowError.edited }
        let contacts = knownVoices
        let enhanced = preferences.workflow.voicesEnhanced
        var draft = original
        var selection = scope ?? SpeakerRecognition.Scope(contacts: original.voiceContactIDs)
        if answers.isEmpty {
            try draft.beginVersion(.voices)
        } else {
            guard original.currentKind == .voices, voiceAudit?.source == original,
                  recognition?.scope == scope else { throw WorkflowError.edited }
        }
        var decisions: [UUID: SpeakerRecognition.Answer] = answers.isEmpty ? [:] : recognition?.decisions ?? [:]
        var rows: [EnrollmentRow] = []
        for answer in answers {
            let clip = answer.clip
            let person = SpeakerRecognition.Identity(answer.name, contact: answer.contact)
            if let id = answer.contact {
                guard selection.contacts?.contains(id) != false,
                      contacts.contains(where: { $0.id == id && $0.name == answer.name }) else { throw WorkflowError.edited }
            } else if !answer.noise, !selection.guests.contains(answer.name) {
                selection.guests.append(answer.name)
            }
            for member in [clip] + answer.additional {
                guard decisions[member.id] == nil,
                      let i = draft.utterances.firstIndex(where: { $0.id == member.id }),
                      draft.utterances[i].track == member.track,
                      draft.utterances[i].start <= member.range.lowerBound, member.range.upperBound <= draft.utterances[i].end,
                      answer.noise || !answer.name.trimmed.isEmpty else { throw WorkflowError.edited }
                decisions[member.id] = answer.noise ? .noise : .person(person)
                if answer.noise { draft.utterances[i].voiceReference = nil }
            }
            guard !answer.noise, answer.useSample,
                  let i = draft.utterances.firstIndex(where: { $0.id == clip.id }) else { continue }
            let line = draft.utterances[i]
            guard !line.overlap, clip.range.upperBound - clip.range.lowerBound >= 1.5 else { throw WorkflowError.edited }
            selection.approvedClips.insert(clip.id)
            draft.utterances[i].voiceReference = .init(name: person.name, contact: person.contact,
                offsets: (clip.range.lowerBound - line.start)..<(clip.range.upperBound - line.start), meetingSample: true)
            if answer.enroll {
                let destination = person.id
                let excerpt = EnrollmentClip(id: clip.id, speaker: destination, track: clip.track, range: clip.range, text: line.text)
                if let j = rows.firstIndex(where: { $0.id == destination }) {
                    rows[j].clips.append(excerpt)
                    rows[j].selected.insert(clip.id)
                } else {
                    let speaker = Speaker(id: destination, name: person.name, color: 0, isMe: false)
                    rows.append(EnrollmentRow(speaker: speaker, clips: [excerpt], selected: [clip.id], contact: answer.contact))
                }
            }
        }
        var updated = contacts
        if !rows.isEmpty {
            let batch = try await EnrollmentBatch.prepare(rows, note: draft, voices: voices, vault: vault,
                                                        enhanced: false, saveReference: false, dual: true)
            var added: [String: UUID] = [:]
            for entry in batch.entries {
                var owner = entry.contact
                for (i, vector) in entry.vectors.enumerated() where entry.records.indices.contains(i) {
                    guard let record = entry.records[i], record.ready else { continue }
                    if let identity = updated.registerSample(vector, evidence: record, reference: nil,
                                                             owner: owner, name: entry.name) {
                        owner = identity
                        selection.contacts?.insert(identity)
                        if entry.contact == nil { added[entry.name] = identity }
                    }
                }
            }
            for (id, decision) in decisions {
                guard case .person(let person) = decision, person.contact == nil, let owner = added[person.name] else { continue }
                decisions[id] = .person(.init(person.name, contact: owner))
            }
            for i in draft.utterances.indices {
                guard selection.approvedClips.contains(draft.utterances[i].id),
                      let ref = draft.utterances[i].voiceReference, ref.contact == nil, let owner = added[ref.name] else { continue }
                draft.utterances[i].voiceReference = .init(name: ref.name, contact: owner, offsets: ref.offsets,
                                                           meetingSample: ref.meetingSample)
            }
        }
        let (next, result) = try await SpeakerRecognition.analyzeWithProgress(draft, vault: vault, directory: updated,
            personal: preferences.personalVoiceID, enhanced: enhanced, backend: preferences.voiceBackend,
            timelines: voiceSourceTimelines, answers: decisions, scope: selection, detectNoise: detectNoise,
            progress: recognitionProgress(original.id))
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
        if selectedID == original.id { speakerGroup = .voices }
        knownVoices = updated
        meetingVoiceCache = nil
        pendingRecognition[original.id] = (result, false)
    }

    func presentRecognition(_ id: UUID) {
        if case .recognition(let active) = sheet, active == id { return }
        guard let (result, enhanced) = pendingRecognition.removeValue(forKey: id),
              !screenLocked, let current = meeting(id), selectedID == id,
              !current.tracks.isEmpty, current.currentKind == .voices, current.versionNumber == result.version,
              sheet == nil, session == nil else { return }
        clearAudit()
        recognition = result
        voiceAudit = VoiceAuditSession(source: current, report: .empty, enhanced: enhanced)
        sheet = .recognition(id)
    }

    func submitAnswers(_ source: Meeting, answers: [VoiceAnswer]) throws {
        guard !answers.isEmpty, jobs[source.id] == nil, !screenLocked, meeting(source.id) == source,
              case .recognition(let active) = sheet, active == source.id, voiceAudit?.source == source,
              let report = recognition, source.currentKind == .voices, source.versionNumber == report.version,
              answers.allSatisfy({ answer in
                  report.representatives.contains { item in
                      item.id == answer.clip.id && item.clip.range == answer.clip.range && answer.additional.isEmpty
                          && !answer.enroll
                  } || report.prompts.contains { group in
                      // Live review may drop matched turns. A submission must
                      // remain a subset of a single original prompt.
                      ([answer.clip] + answer.additional).allSatisfy { clip in
                          group.clips.contains { $0.id == clip.id && $0.range == clip.range && $0.track == clip.track }
                      }
                  }
              }),
              !voiceStorageError, !dirty.contains(source.id) else { throw WorkflowError.edited }
        run(source.id, String(localized: "Identify speakers")) { [self] in
            try await recognize(source, answers: answers, show: true, scope: report.scope)
        }
    }
}
