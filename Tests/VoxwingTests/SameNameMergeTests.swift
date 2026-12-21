import AVFoundation
import Foundation
import Testing
@testable import FinchEngine
@testable import Voxwing

@MainActor @Suite struct SameNameMergeTests {
    private func demoWorkspace() -> Workspace {
        let app = Workspace(demo: true)
        app.sessionGate = SessionGate(consoleReady: { true })
        app.bootstrap()
        return app
    }

    @Test func assigningTheLastSampleKeepsOtherChecksAndTheManualDecision() throws {
        var note = Meeting(title: "Test", origin: .imported)
        note.tracks = [.imported]
        let a = note.addSpeaker(name: "A"), b = note.addSpeaker()
        let existing = Utterance(speaker: a, start: 0, end: 4, text: "Existing", track: .imported)
        let sample = Utterance(speaker: b, start: 5, end: 9, text: "Sample", track: .imported)
        let check = VoiceCheck(line: existing, contact: UUID(), primary: 0.8, verifier: 0.7)
        note.utterances = [existing, sample]
        note.voiceChecks = [check]
        note.recap.overview = "[[\(b)]]"
        try note.selectVoiceSamples([sample.id], replacing: [], targets: [a], assigningFrom: b)
        note.replaceMeetingSamples([], replacing: [sample.id])
        #expect(note.speaker(b) == nil && note.recap.overview == "[[\(a)]]")
        #expect(note.voiceChecks == [check] && note.utterances[0] == existing)
        #expect(note.utterances[1].speaker == a && note.utterances[1].edited)
        #expect(note.meetingVoiceSamples == nil)
    }

    @Test func matchingAnExistingNameAssignsOnlyChosenSamples() throws {
        var note = Meeting(title: "Test", origin: .imported)
        note.tracks = [.imported]
        let a = note.addSpeaker(name: "A"), b = note.addSpeaker(name: "B")
        for (i, speaker) in [a,b,b,b,b].enumerated() {
            let start = Double(i * 5)
            note.utterances.append(Utterance(speaker: speaker, start: start, end: start + 4,
                                              text: "Sample", track: .imported))
        }
        let lines = note.utterances
        note.meetingVoiceSamples = [lines[0].id]
        note.confirmedVoiceExamples = [lines[2].id]
        note.utterances[3].edited = true
        try note.selectVoiceSamples([lines[1].id], replacing: [], targets: [a], assigningFrom: b)
        #expect(note.utterances.map(\.speaker) == [a,a,b,b,b])
        #expect(note.meetingVoiceSamples == [lines[0].id, lines[1].id])
        #expect(note.utterances[1].edited && note.confirmedVoiceExamples == [lines[2].id])
        #expect(note.utterances[3].edited && !note.utterances[4].edited)
        let me = note.addSpeaker(isMe: true)
        note.mergeSpeaker(a, into: me)
        #expect(note.meetingVoiceSamples == nil)
    }

    @Test(arguments: [false,true]) func matchingOneVoiceMergesIDsAndAllowsUndo(manualName: Bool) throws {
        let app = demoWorkspace()
        defer { app.shutdown() }
        let person = KnownVoice(name: "Casey", vector: [1,0])
        app.knownVoices = [person]
        var note = Meeting(title: "Demo", origin: .imported)
        note.tracks = [.imported]
        let a = note.addSpeaker(name: manualName ? person.name : "")
        let b = note.addSpeaker()
        let c = note.addSpeaker()
        note.utterances = [a,b,c].enumerated().map { offset, speaker in
            let start = Double(offset * 10)
            return Utterance(speaker: speaker, start: start, end: start + Double(offset+1), text: "word", track: .imported)
        }
        note.recap.overview = "[[\(c)]]"
        note.recap.items = [RecapItem(kind: .action, body: "[[\(b)]]", owner: c, citation: note.utterances[2].id)]
        note.previousRecap = note.recap
        try #require(app.insert(note))
        var matched = note.speakers
        for index in matched.indices { matched[index].suggestVoice(person, similarity: 0.72) }
        #expect(try app.saveVoiceMatches(note, speakers: matched, checks: [], automatic: false) == 2)
        let after = try #require(app.meeting(note.id))
        #expect(after.speakers.map(\.id) == [a])
        #expect(after.speakers[0].name == (manualName ? person.name : ""))
        #expect(after.speakers[0].suggestedName == (manualName ? nil : person.name))
        #expect(after.utterances.map(\.speaker) == [a,a,a])
        #expect(after.utterances.map(\.id) == note.utterances.map(\.id))
        #expect(after.recap.items.first?.owner == a && after.recap.items.first?.body == "[[\(a)]]")
        #expect(after.previousRecap == after.recap && after.recap.overview == "[[\(a)]]")
        #expect(after.canUndoRegroup && !after.hasRepeatedVoiceHints)
        #expect(after.confirmedVoiceExamples == note.confirmedVoiceExamples)
        #expect(!after.export(.json).contains(person.id.uuidString))
        #expect(app.knownVoices == [person])
        app.restoreTranscript(note.id)
        let original = try #require(app.meeting(note.id))
        #expect(original.speakers == note.speakers && original.utterances == note.utterances)
        #expect(original.recap == note.recap && original.confirmedVoiceExamples == note.confirmedVoiceExamples)
    }

    @Test func oldMatchingRequiresUniqueDirectoryNameAndExplicitAction() {
        let person = KnownVoice(name: "Lee", vector: [1,0])
        let other = KnownVoice(name: "Lee", vector: [0,1])
        var note = Meeting(title: "Old", origin: .room)
        for i in 0..<3 {
            let id = note.addSpeaker()
            note.speakers[i].suggestedName = person.name
            if i != 2 { note.speakers[i].voiceSuggestion = true }
            let start = Double(i * 8)
            note.utterances.append(Utterance(speaker: id, start: start, end: start+3, text: "text", track: .microphone))
        }
        #expect(note.hasRepeatedVoiceHints && note.voiceConsolidation(in: [person]).isEmpty)
        #expect(note.voiceConsolidation(in: [person], includeLegacy: true) == ["p2":"p1"])
        note.voiceContactIDs = [person.id]
        #expect(note.voiceConsolidation(in: [person,other], includeLegacy: true).isEmpty)
        note.speakers[1].suggestedVoiceID = UUID()
        #expect(note.voiceConsolidation(in: [person], includeLegacy: true).isEmpty)
    }

    @Test func incompleteReviewProtectsDisputedGroupAndWorkflowKeepsExistingUndo() throws {
        let app = demoWorkspace()
        defer { app.shutdown() }
        let contact = KnownVoice(name: "New", vector: [1,0])
        let alternative = KnownVoice(name: "Alternative", vector: [0,1])
        app.knownVoices = [contact, alternative]
        var note = Meeting(title: "Demo", origin: .room)
        for i in 0..<3 {
            let id = note.addSpeaker()
            let start = Double(i * 8)
            note.utterances.append(Utterance(speaker: id, start: start, end: start+3, text: "word", track: .microphone))
        }
        note.saveTranscriptRevision()
        note.utterances[0].text = "After retranscription"
        let check = VoiceCheck(line: note.utterances[2], contact: alternative.id, primary: 0.8, verifier: 0.9)
        note.voiceChecks = [check]
        try #require(app.insert(note))
        var speakers = note.speakers
        for i in speakers.indices { speakers[i].suggestVoice(contact, similarity: nil) }
        speakers[0].suggestedName = "Before rename"
        #expect(try app.saveVoiceMatches(note, speakers: speakers, checks: [], automatic: true) == 1)
        var after = try #require(app.meeting(note.id))
        #expect(after.speakers.first?.suggestedName == "New")
        #expect(after.voiceChecks == [check])
        #expect(after.utterances.map(\.speaker) == ["p1","p1","p3"])
        #expect(try app.saveVoiceMatches(after, speakers: after.speakers, checks: [], automatic: false,
                                         resolved: [UUID()]) == 0)
        #expect(app.meeting(note.id)?.voiceChecks == [check])
        #expect(try app.saveVoiceMatches(after, speakers: after.speakers, checks: [], automatic: false,
                                         resolved: [check.id]) == 1)
        #expect(app.meeting(note.id)?.voiceChecks == nil)
        #expect(app.meeting(note.id)?.speakers.count == 1)
        after.speakers[1].suggestedName = "Old suggestion"
        #expect(after.hasRepeatedVoiceHints)
        after.restoreTranscript()
        #expect(after.utterances[0].text == "word" && after.speakers.count == 3)
    }

    @Test func selectionTracksNameWithoutTakingOverManualChoices() {
        var note = Meeting(title: "Demo", origin: .room)
        note.addSpeaker()
        let a = note.addSpeaker(name: "林一")
        let b = note.addSpeaker(name: "林一平")
        let source = note.speakers[0]
        var selection = SpeakerMergeSelection()
        #expect(selection.id == nil)
        selection.update(" 林一 ", for: source, in: note, directory: [])
        #expect(selection.id == a && selection.manual == nil)
        selection.update("林一平", for: source, in: note, directory: [])
        #expect(selection.id == b)
        selection.select(nil, for: "林一平")
        selection.update("林一平 ", for: source, in: note, directory: [])
        #expect(selection.id == nil)
        selection.update("林一", for: source, in: note, directory: [])
        #expect(selection.id == a)
        selection.update("", for: source, in: note, directory: [])
        #expect(selection.id == nil)
        selection.select(b, for: "")
        selection.update("林一", for: source, in: note, directory: [])
        #expect(selection.manual == b && selection.automatic == nil)
    }

    @Test func doesNotInferIdentityFromHintsNoiseOrAmbiguousNames() {
        var note = Meeting(title: "Demo", origin: .call)
        note.addSpeaker()
        note.addSpeaker(name: "Chris", isMe: true)
        note.addSpeaker(name: "A")
        note.speakers[2].isNoise = true
        note.addSpeaker()
        note.speakers[3].suggestedName = "A"
        note.speakers[3].voiceSuggestion = true
        let source = note.speakers[0]
        var selection = SpeakerMergeSelection()
        for name in ["Chris", "A", " ", note.speakers[3].label] {
            selection.update(name, for: source, in: note, directory: [])
            #expect(selection.id == nil)
        }
        let target = note.addSpeaker(name: "A")
        selection.update("A", for: source, in: note, directory: [])
        #expect(selection.id == target)
        let voices = [KnownVoice(name: "A", vector: [1, 0]), KnownVoice(name: "A", vector: [0, 1])]
        selection.update("A", for: source, in: note, directory: voices)
        #expect(selection.id == nil)
        note.addSpeaker(name: "A")
        selection.update("A", for: source, in: note, directory: [])
        #expect(selection.id == nil)
        selection.update("A", for: note.speakers[1], in: note, directory: [])
        #expect(selection.id == nil)
    }

    @Test func newContactAndRestrictedRosterCannotConflateNamesakes() {
        let directory = [KnownVoice(name: "A", vector: [1, 0]), KnownVoice(name: "A", vector: [0, 1])]
        var note = Meeting(title: "Review", origin: .room)
        note.voiceContactIDs = [directory[0].id]
        note.addSpeaker()
        note.addSpeaker(name: "A")
        let source = note.speakers[0]
        var selection = SpeakerMergeSelection()
        selection.update("A", for: source, in: note, directory: [directory[0]])
        #expect(selection.target(creatingContact: true, directory: [directory[0]]) == nil)
        #expect(selection.target(creatingContact: false, directory: [directory[0]]) == note.speakers[1])
        #expect(note.matchingContacts(directory).count == 1)
        selection.update("A", for: source, in: note, directory: directory)
        #expect(selection.id == nil)
        note.rename(source.id, to: "A")
        selection.update(" A ", for: note.speakers[0], in: note, directory: [])
        #expect(selection.id == nil)
    }

    @Test(arguments: [false, true])
    func shortTurnMergesOnSaveAndKeepsReferences(hasExplicitAnchor: Bool) throws {
        let app = demoWorkspace()
        defer { app.shutdown() }
        var note = Meeting(title: "Review", origin: .room)
        note.tracks = [.microphone]
        let source = note.addSpeaker()
        let target = note.addSpeaker(name: "林一")
        let short = Utterance(speaker: source, start: 1, end: 3, text: "Short", track: .microphone)
        let long = Utterance(speaker: target, start: 6, end: 15, text: "Long", track: .microphone)
        note.utterances = [short, long]
        if hasExplicitAnchor { note.confirmedVoiceExamples = [long.id] }
        note.recap.overview = "Owner [[\(source)]]"
        note.recap.items = [RecapItem(kind: .action, body: "Task", owner: source, citation: short.id)]
        note.previousRecap = note.recap
        try #require(app.insert(note))
        let vault = try #require(app.vault)
        let track = vault.audio(.microphone, for: note.id)
        let audio = try AudioFiles.writableFile(track)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 240_000))
        buffer.frameLength = buffer.frameCapacity
        buffer.int16ChannelData?[0].update(repeating: 10, count: Int(buffer.frameLength))
        try audio.write(from: buffer)
        audio.close()
        let original = try Data(contentsOf: track)
        #expect(app.nameOptions(for: note, excluding: source).contains("林一"))
        var selection = SpeakerMergeSelection()
        selection.update("林一", for: note.speakers[0], in: note, directory: [])
        #expect(app.meeting(note.id)?.speakers.count == 2)
        let voices = app.knownVoices
        let matched = try #require(selection.automatic)
        try app.confirmSpeaker(note.speakers[0], in: note, name: "林一", learn: nil, mergingInto: matched)
        let saved = try #require(app.meeting(note.id))
        #expect(saved.speakers.map(\.id) == [target])
        #expect(saved.utterances.map(\.speaker) == [target, target])
        #expect(saved.utterances.map(\.id) == [short.id, long.id])
        #expect(saved.utterances.map(\.text) == ["Short", "Long"])
        let expected: Set<UUID> = hasExplicitAnchor ? [long.id, short.id] : [short.id]
        #expect(saved.confirmedVoiceExamples == expected)
        #expect(saved.recap.items.first?.owner == target && saved.previousRecap?.items.first?.owner == target)
        #expect(saved.recap.items.first?.citation == short.id)
        #expect(saved.render(saved.recap.overview) == "Owner 林一")
        #expect(app.knownVoices == voices)
        #expect(try Data(contentsOf: track) == original)
        #expect(try vault.load().meetings.first(where: { $0.id == note.id }) == saved)
    }

    @Test func staleTargetIsRejectedAndKeepingSeparatePersists() throws {
        let app = demoWorkspace()
        defer { app.shutdown() }
        var note = Meeting(title: "Review", origin: .room)
        note.addSpeaker()
        let target = note.addSpeaker(name: "A")
        try #require(app.insert(note))
        var selection = SpeakerMergeSelection()
        selection.update("A", for: note.speakers[0], in: note, directory: [])
        app.change(note.id) { $0.rename(target, to: "B") }
        #expect(throws: Workspace.WorkflowError.self) {
            try app.confirmSpeaker(note.speakers[0], in: note, name: "A", learn: nil, mergingInto: selection.automatic)
        }
        let latest = try #require(app.meeting(note.id))
        #expect(latest.speakers.map(\.name) == ["", "B"])
        selection.update("B", for: latest.speakers[0], in: latest, directory: [])
        selection.select(nil, for: "B")
        try app.confirmSpeaker(latest.speakers[0], in: latest, name: "B", learn: nil, mergingInto: selection.automatic)
        #expect(app.meeting(note.id)?.speakers.map(\.name) == ["B", "B"])
    }
}
