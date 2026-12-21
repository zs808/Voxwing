import FinchEngine
import Foundation

/// Restore the provenance of older vectors and optionally produce one reference per person.
/// Neither operation enrolls new speech or changes the meeting's speaker assignments.
struct VoiceReferenceRecovery: Sendable {
    let contact: KnownVoice
    var links: [Int: KnownVoice.Evidence] = [:]
    var reference: (index: Int, audio: Data)?

    static func eligible(_ note: Meeting, lookup: (UUID) -> Meeting?) -> Bool {
        guard !note.localOnly, !note.tracks.isEmpty, note.state != .recording else { return false }
        guard let edit = note.recordingEdit else { return true }
        return !edit.undone && edit.pieces.allSatisfy { piece in
            guard let original = lookup(piece.source) else { return false }
            return !original.localOnly && original.state != .recording && !original.tracks.isEmpty
        }
    }

    private static func matchesSource(_ item: KnownVoice.Evidence, note: Meeting, person: KnownVoice,
                                      directory: [KnownVoice]) -> Bool {
        guard item.source == note.id, note.tracks.contains(item.track), item.start.isFinite,
              item.start >= 0, (3...10.001).contains(item.seconds),
              let line = note.utterances.first(where: { $0.id == item.line && $0.track == item.track }),
              !line.overlap, let speaker = note.speaker(line.speaker), speaker.isIndividual,
              speaker.name == person.name || (speaker.name.isEmpty && !line.edited),
              line.start <= item.start + 0.001, line.end > item.start else { return false }
        if directory.contains(where: { other in
            other.id != person.id && other.evidence?.values.contains(where: {
                $0.source == note.id && $0.line == item.line
            }) == true
        }) { return false }
        return !note.utterances.contains {
            $0.track == item.track && $0.start < item.start + item.seconds - 0.0001 &&
            $0.end > item.start + 0.0001 && ($0.speaker != line.speaker || $0.overlap)
        }
    }

    @concurrent static func find(_ person: KnownVoice, directory: [KnownVoice], meetings: [Meeting],
                                 voices: VoiceEngine, vault: NotebookVault, tryLegacy: Bool,
                                 linksOnly: Bool) async throws -> Self {
        var result = Self(contact: person)
        let samples = person.samples
        let byID = Dictionary(uniqueKeysWithValues: meetings.map { ($0.id, $0) })
        var legacy = Set(samples.indices.filter { person.evidence?[$0] == nil && samples[$0].count == 256 })
        let transcriber = FileTranscriber(voices: voices)
        // A name only narrows the search. Reproduce the old enrollment vector
        // before associating a source, even if just one person shares the name.
        for note in meetings {
            if !tryLegacy || legacy.isEmpty { break }
            try Task.checkCancellation()
            let speakers = note.speakers.filter { $0.isIndividual && $0.name == person.name }
            guard !speakers.isEmpty, eligible(note, lookup: { byID[$0] }) else { continue }
            let sources = note.recordingEdit?.pieces.map(\.source) ?? [note.id]
            let hasEnhanced = sources.contains { id in
                note.tracks.contains { vault.hasEnhancedAudio($0, for: id) }
            }
            for enhanced in (hasEnhanced ? [false, true] : [false]) {
                for speaker in speakers where !legacy.isEmpty {
                    let clips = try? await transcriber.correctionSamples(for: note, speaker: speaker.id, vault: vault,
                                                                         enhanced: enhanced, limit: 6)
                    try Task.checkCancellation()
                    for candidate in clips ?? [] {
                        let clip = candidate.excerpt
                        let matches = legacy.filter { (VoiceQuality.cosine(samples[$0], candidate.vector) ?? -1) >= 0.99999 }
                        guard matches.count == 1, let index = matches.first,
                              !directory.contains(where: { other in
                                  other.id != person.id && other.samples.contains(where: {
                                      (VoiceQuality.cosine($0, candidate.vector) ?? -1) >= 0.99999
                                  })
                              }) else { continue }
                        var item = KnownVoice.Evidence(source: note.id, line: clip.id, track: clip.track,
                            start: clip.range.lowerBound, seconds: clip.duration, enhanced: enhanced)
                        guard matchesSource(item, note: note, person: person, directory: directory) else { continue }
                        item.rating = await EnrollmentClip.rating(item, note: note, vault: vault,
                                                                 person: person, directory: directory)
                        result.links[index] = item
                        legacy.remove(index)
                    }
                }
            }
        }
        guard !linksOnly, person.referenceMP3 == nil else { return result }
        var items = person.evidence ?? [:]
        items.merge(result.links) { old, _ in old }
        let quality = VoiceQuality.assess(person, in: directory)
        func priority(_ index: Int) -> Float {
            let match = quality.agreement[index] ?? 0.5
            let rating = Float(items[index]?.rating?.score ?? 60)
            return match - (quality.rival[index] ?? 0) + rating / 100
        }
        for index in samples.indices.sorted(by: { priority($0) > priority($1) }) {
            try Task.checkCancellation()
            guard let item = items[index], let note = byID[item.source], eligible(note, lookup: { byID[$0] }),
                  matchesSource(item, note: note, person: person, directory: directory),
                  let bytes = try? AudioFiles.reference(note, track: item.track, vault: vault, enhanced: item.enhanced,
                                                       start: item.start, duration: min(6, item.seconds)),
                  !bytes.isEmpty else { continue }
            result.reference = (index, bytes)
            break
        }
        return result
    }
}

extension Workspace {
    func allowsReference(from note: Meeting) -> Bool {
        VoiceReferenceRecovery.eligible(note, lookup: { meeting($0) })
    }

    func fillVoiceReferences(_ ids: Set<UUID>, linksOnly: Bool = false, progress: (Int, Int) -> Void) async throws -> Int {
        guard !demo, !screenLocked, !voiceStorageError, let vault else { throw WorkflowError.edited }
        let snapshot = knownVoices
        let missing = snapshot.filter { ids.contains($0.id) && (linksOnly || $0.referenceMP3 == nil) }
        let sources = meetings.filter { busy[$0.id] == nil }
        let byID = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0) })
        var results: [VoiceReferenceRecovery] = []
        for (offset, person) in missing.enumerated() {
            try Task.checkCancellation()
            guard !screenLocked else { throw CancellationError() }
            progress(offset + 1, missing.count)
            let result = try await VoiceReferenceRecovery.find(person, directory: snapshot, meetings: sources,
                voices: voices, vault: vault, tryLegacy: installed.contains(.speakers), linksOnly: linksOnly)
            results.append(result)
        }
        try Task.checkCancellation()
        guard !screenLocked, !voiceStorageError, self.vault?.root == vault.root,
              knownVoices == snapshot else { throw WorkflowError.edited }
        func unchanged(_ id: UUID) -> Bool {
            guard let note = meeting(id), busy[id] == nil, note == byID[id], allowsReference(from: note) else { return false }
            return note.recordingEdit?.pieces.allSatisfy {
                busy[$0.source] == nil && meeting($0.source) == byID[$0.source]
            } ?? true
        }
        var updated = knownVoices
        var count = 0
        for result in results {
            guard let i = updated.firstIndex(of: result.contact) else { continue }
            for (index, item) in result.links where unchanged(item.source) {
                updated[i].attach(item, at: index)
                if linksOnly { count += 1 }
            }
            if let reference = result.reference, updated[i].referenceMP3 == nil,
               let item = updated[i].evidence?[reference.index], unchanged(item.source) {
                updated[i].referenceMP3 = reference.audio
                updated[i].referenceSample = reference.index
                count += 1
            }
        }
        if updated != knownVoices {
            try vault.saveVoices(updated)
            knownVoices = updated
        }
        return count
    }
}
