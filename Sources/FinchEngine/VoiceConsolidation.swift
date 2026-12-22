import Foundation

/// Never use a truncated chip title or a restricted roster to disambiguate a
/// name. Only older voice hints without an identifier need a name lookup.
struct VoiceIdentityIndex {
    private let byID: [UUID: KnownVoice]
    private let names: [String: [KnownVoice]]

    init(_ directory: [KnownVoice]) {
        byID = Dictionary(directory.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        names = Dictionary(grouping: directory, by: { $0.name.trimmed })
    }

    func unique(_ name: String) -> KnownVoice? {
        guard let key = name.nonEmpty, let matches = names[key], matches.count == 1 else { return nil }
        return matches.first
    }

    /// A contact may have been renamed since a speaker was confirmed. Never
    /// reuse their old label as a merge target for a different contact.
    func confirmedSpeakers(_ speakers: [Speaker]) -> [UUID: [Speaker]] {
        var groups: [UUID: [Speaker]] = [:]
        for speaker in speakers where speaker.isIndividual && !speaker.name.trimmed.isEmpty {
            if let id = speaker.confirmedVoiceID ?? unique(speaker.name)?.id {
                groups[id, default: []].append(speaker)
            }
        }
        return groups
    }

    func suggested(_ speaker: Speaker, includeLegacy: Bool = true) -> KnownVoice? {
        guard speaker.needsName, speaker.voiceSuggestion == true,
              let hint = speaker.suggestedName?.nonEmpty else { return nil }
        if let id = speaker.suggestedVoiceID { return byID[id] }
        return includeLegacy ? unique(hint) : nil
    }
}

extension Meeting {
    /// Keep menu construction cheap even for long recordings. The actual
    /// command checks the full roster, voice evidence and per-line conflicts.
    public var hasRepeatedVoiceHints: Bool {
        var seen = Set<String>()
        var hints = Set<String>()
        var identities = Set<UUID>()
        for person in speakers where !person.isMe && person.isIndividual {
            if let name = person.name.nonEmpty { seen.insert(name) }
        }
        for person in speakers where person.needsName && person.voiceSuggestion == true {
            if let id = person.suggestedVoiceID, !identities.insert(id).inserted { return true }
            guard let name = person.suggestedName?.nonEmpty else { continue }
            if seen.contains(name) || !hints.insert(name).inserted { return true }
        }
        return false
    }

    /// A plan maps only disposable speaker IDs to stable survivors. No chains.
    /// Never move a human judgement, a disputed group, or an overlapping turn
    /// just because a representative clip sounded similar.
    public func voiceConsolidation(in directory: [KnownVoice], includeLegacy: Bool = false,
                                   timelines: [UUID: RecordingEdit] = [:]) -> [String: String] {
        let index = VoiceIdentityIndex(directory)
        let disputed = Set((voiceChecks ?? []).map(\.speaker))
        let named = index.confirmedSpeakers(speakers)
        var candidates: [UUID: [String]] = [:]
        var targets: [UUID: String] = [:]
        for speaker in speakers {
            guard !disputed.contains(speaker.id),
                  let person = index.suggested(speaker, includeLegacy: includeLegacy),
                  voiceContactIDs?.contains(person.id) != false else { continue }
            if let existing = named[person.id] {
                guard existing.count == 1, let target = existing.first, !target.isMe,
                      !disputed.contains(target.id) else { continue }
                targets[person.id] = target.id
            }
            candidates[person.id, default: []].append(speaker.id)
        }
        guard candidates.contains(where: { $0.value.count > 1 || targets[$0.key] != nil }) else { return [:] }
        let protected = VoiceRegrouping.protectedLines(self, directory: directory, timelines: timelines)
        var locked = Set<String>()
        var active = Set<String>()
        for line in utterances {
            active.insert(line.speaker)
            if line.overlap || protected.contains(line.id) { locked.insert(line.speaker) }
        }

        var merges: [String: String] = [:]
        for (id, group) in candidates {
            let allowed = group.filter { active.contains($0) && !locked.contains($0) }
            guard let target = targets[id] ?? allowed.first else { continue }
            for source in allowed where source != target { merges[source] = target }
        }
        return merges
    }

    /// Merging a suggestion never creates an artificial confirmation.
    public mutating func consolidateVoices(_ merges: [String: String], directory: [KnownVoice]) {
        guard !merges.isEmpty else { return }
        let targets = Set(merges.values)
        let index = VoiceIdentityIndex(directory)
        for i in speakers.indices where targets.contains(speakers[i].id) {
            let speaker = speakers[i]
            if let contact = index.suggested(speaker) {
                speakers[i].suggestedVoiceID = contact.id
                speakers[i].suggestedName = index.unique(contact.name) == nil ? contact.displayName : contact.name
            }
        }
        // mergeSpeaker updates both current and previous recaps and owners.
        // Preserve the chosen target's suggestion instead of reconciling text.
        for (source, target) in merges { mergeSpeaker(source, into: target) }
    }
}
