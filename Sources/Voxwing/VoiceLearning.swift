import FinchEngine
import Foundation

private extension KnownVoice {
    var enrollment: KnownVoice {
        var copy = self
        copy.corrections = nil
        return copy
    }
}

extension Array where Element == KnownVoice {
    /// Learning only affects local suggestions. It changes neither a
    /// reference already in use nor the directory used for diarization.
    func sameEnrollments(as other: [KnownVoice]) -> Bool {
        elementsEqual(other) { $0.enrollment == $1.enrollment }
    }

    func containsEnrollment(_ reference: KnownVoice) -> Bool {
        contains { $0.id == reference.id && $0.enrollment == reference.enrollment }
    }
}

/// A name can be typed or chosen from the directory. Only a deliberate
/// selection can disambiguate two people with the same name.
enum VoiceLearning {
    /// A saved suggestion can outlive the contact's old name or department.
    static func suggestion(for speaker: Speaker, in directory: [KnownVoice]) -> String? {
        guard speaker.voiceSuggestion == true, let id = speaker.suggestedVoiceID else { return speaker.suggestedName }
        guard let person = directory.first(where: { $0.id == id }) else { return nil }
        return directory.contains { $0.id != id && $0.name == person.name } ? person.displayName : person.name
    }

    static func contact(named name: String, selected: UUID?, in roster: [KnownVoice]) -> KnownVoice? {
        let matches = roster.filter { $0.name == name.trimmed }
        if let selected { return matches.first { $0.id == selected } }
        return matches.count == 1 ? matches[0] : nil
    }
}

extension Workspace {
    func canLearnVoice(in note: Meeting) -> Bool {
        !demo && !voiceStorageError && !screenLocked && preferences.matchVoices && preferences.learnVoices &&
            installed.contains(.speakers) && !note.localOnly && note.state == .ready && !note.tracks.isEmpty &&
            session == nil && pendingVoiceSessions.isEmpty && referenceJobs.isEmpty
    }

    /// Drop only observations containing audio that was just reassigned.
    func retireLearning(in id: UUID, lines: Set<UUID>, keeping selected: UUID? = nil, name: String? = nil) {
        guard !lines.isEmpty, !dirty.contains(id), !voiceStorageError, !screenLocked, let vault else { return }
        var revised = knownVoices
        for i in revised.indices {
            if let selected, revised[i].id == selected { continue }
            if selected == nil && revised[i].name == name { continue }
            revised[i].corrections?.removeAll { $0.uses(id, lines: lines) }
            if revised[i].corrections?.isEmpty == true { revised[i].corrections = nil }
        }
        guard revised != knownVoices else { return }
        do {
            try vault.saveVoices(revised)
            knownVoices = revised
        } catch { report(error) }
    }

    func validateSpeaker(_ speaker: Speaker, in note: Meeting, name: String, mergingInto target: Speaker?) throws {
        guard !screenLocked, let current = meeting(note.id), current.speaker(speaker.id) == speaker,
              current.utterances == note.utterances, current.tracks == note.tracks,
              current.recordingEdit == note.recordingEdit, current.voiceContactIDs == note.voiceContactIDs,
              current.localOnly == note.localOnly, speaker.isIndividual else { throw WorkflowError.edited }
        if let target {
            let match = SpeakerMergeSelection.match(name, for: speaker, in: current, directory: knownVoices)
            guard match == target else { throw WorkflowError.edited }
        }
    }

    /// Save the human edit first. A missing, weak, or cancelled voice sample
    /// must never undo that edit or change an existing reference recording.
    func confirmSpeaker(_ speaker: Speaker, in note: Meeting, name: String, selected: UUID? = nil,
                        learn contact: KnownVoice? = nil, mergingInto target: Speaker? = nil,
                        preview: UUID? = nil, meetingOnly: Bool = false) throws {
        try validateSpeaker(speaker, in: note, name: name, mergingInto: target)
        let example = preview ?? note.speakerExamples[speaker.id]?.id
        if let preview, !note.utterances.contains(where: { $0.id == preview && $0.speaker == speaker.id }) {
            throw WorkflowError.edited
        }
        let lines = Set(note.utterances.lazy.filter { $0.speaker == speaker.id }.map(\.id))
        let survivor = target?.id ?? speaker.id
        if let selected {
            guard let person = knownVoices.first(where: { $0.id == selected }),
                  person.name.trimmed == name.trimmed || person.displayName.trimmed == name.trimmed,
                  target?.confirmedVoiceID == nil || target?.confirmedVoiceID == selected else { throw WorkflowError.edited }
        }
        change(note.id) { meeting in
            if let target {
                meeting.mergeSpeaker(speaker.id, into: target.id)
                if let selected, target.name == name.trimmed, target.confirmedVoiceID == nil {
                    meeting.rename(target.id, to: name, voiceID: selected)
                }
            } else {
                meeting.rename(speaker.id, to: name, voiceID: selected)
            }
            if !name.trimmed.isEmpty, !note.tracks.isEmpty, let example {
                if meeting.confirmedVoiceExamples == nil { meeting.confirmedVoiceExamples = [] }
                meeting.confirmedVoiceExamples?.insert(example)
            }
        }
        guard !dirty.contains(note.id), let saved = meeting(note.id) else { throw WorkflowError.unsaved }
        if let target {
            vectors[note.id]?[speaker.id] = nil
            vectors[note.id]?[target.id] = nil
        }
        if meetingOnly { return }
        retireLearning(in: saved.id, lines: lines, keeping: selected ?? contact?.id, name: name.trimmed)
        guard let contact, contact.name == name.trimmed, canLearnVoice(in: saved), let vault,
              saved.matchingContacts(knownVoices).contains(contact),
              contact.corrections?.contains(where: { $0.uses(saved.id, lines: lines) }) != true else { return }
        let enhanced = preferences.workflow.voicesEnhanced
        run(saved.id, String(localized: "Learning from your confirmation")) { [self] in
            do {
                // The merged speaker may have a longer sample. Learn only
                // the original excerpt the user actually had in this sheet.
                guard let example = EnrollmentClip.example(in: note, speaker: speaker.id, preview: preview) else { return }
                let samples = try await FileTranscriber(voices: voices).samples(for: saved, vault: vault,
                    excerpts: [example], enhanced: enhanced)
                let evidence = try await EnrollmentClip.evidence([example], note: saved, vault: vault,
                    enhanced: enhanced, dual: installed.contains(.turnReview))
                try Task.checkCancellation()
                guard canLearnVoice(in: saved), let latest = meeting(saved.id), !dirty.contains(saved.id),
                      latest.utterances == saved.utterances, latest.speaker(survivor) == saved.speaker(survivor),
                      latest.tracks == saved.tracks, latest.recordingEdit == saved.recordingEdit,
                      latest.localOnly == saved.localOnly, latest.voiceContactIDs == saved.voiceContactIDs,
                      let index = knownVoices.firstIndex(of: contact) else { return }
                var updated = knownVoices
                let vectors = samples.map(\.vector)
                let clips = VoiceMatcher.consensus(vectors)?.indices.map { samples[$0].excerpt } ?? []
                let used = Set(saved.utterances.lazy.filter { line in
                    lines.contains(line.id) && line.speaker == survivor && clips.contains {
                        $0.track == line.track && line.start < $0.range.upperBound && line.end > $0.range.lowerBound
                    }
                }.map(\.id))
                guard !used.isEmpty, updated[index].learn(from: vectors, source: saved.id, lines: used,
                                                          originals: knownVoices.enrolledProfiles) else {
                    notify(String(localized: "Name saved. No new reliable voice sample."), icon: "info.circle.fill")
                    return
                }
                if var history = updated[index].corrections, !history.isEmpty {
                    history[history.count-1].evidence = evidence[example.id]
                    updated[index].corrections = history
                }
                try vault.saveVoices(updated)
                knownVoices = updated
                notify(String(format: String(localized: "Updated %@’s voiceprint on this Mac."), contact.name))
            } catch {
                if !Task.isCancelled {
                    notify(String(localized: "Name saved. Couldn’t update the voiceprint."), icon: "info.circle.fill")
                }
            }
        }
    }
}
