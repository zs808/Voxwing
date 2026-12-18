import AVFoundation
import Foundation
import Testing
@testable import FinchEngine
@testable import Voxwing

@MainActor @Suite struct SameNameMergeTests {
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
        let app = Workspace(demo: true)
        app.bootstrap()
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
        #expect(saved.confirmedVoiceExamples == [long.id, short.id])
        #expect(saved.recap.items.first?.owner == target && saved.previousRecap?.items.first?.owner == target)
        #expect(saved.recap.items.first?.citation == short.id)
        #expect(saved.render(saved.recap.overview) == "Owner 林一")
        #expect(app.knownVoices == voices)
        #expect(try Data(contentsOf: track) == original)
        #expect(try vault.load().meetings.first(where: { $0.id == note.id }) == saved)
    }

    @Test func staleTargetIsRejectedAndKeepingSeparatePersists() throws {
        let app = Workspace(demo: true)
        app.bootstrap()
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
