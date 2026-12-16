import FinchEngine
import Foundation

enum Example {
    static func review() -> Meeting {
        var note = Meeting(title: String(localized: "Mobile release review"), origin: .sample, appName: "Google Meet",
                           startedAt: .now.addingTimeInterval(-2_100))
        let maya = note.addSpeaker()
        let jules = note.addSpeaker(name: "Jules")
        let me = note.addSpeaker(isMe: true)
        note.duration = 1_493
        note.invitees = ["Maya Chen", "Jules Reed"]
        note.speakers[0].suggestedName = "Maya Chen"
        note.speakers[0].suggestionReason = String(localized: "You addressed Maya just before a reply at 18:12")
        note.tags = [String(localized: "Mobile"), String(localized: "Launch")]
        note.pinned = true
        func phrase(_ id: String, _ start: Double, _ text: String) -> Utterance {
            Utterance(speaker: id, start: start, end: start + 5.2, text: text,
                      track: id == me ? .microphone : .system)
        }
        note.utterances = [
            phrase(me, 12, String(localized: "We have two dates to settle today. Can we invite the beta group on Friday?")),
            phrase(jules, 21, String(localized: "I have the invite ready. The only thing I'm waiting on is the latest build.")),
            phrase(maya, 37, String(localized: "The sign-in crash only happens when an old session has expired. I can reproduce it now.")),
            phrase(me, 371, String(localized: "How big should the first group be?")),
            phrase(jules, 379, String(localized: "Let's keep it to the 50 people on the waitlist. We can open it up after the weekend.")),
            phrase(maya, 842, String(localized: "If we see the same crash in the beta, we should pause the public release.")),
            phrase(me, 1000, String(localized: "Let's keep Friday for the beta, but hold the public release until we fix the sign-in crash.")),
            phrase(me, 1089, String(localized: "Maya, can you take that one?")),
            phrase(maya, 1092, String(localized: "Yes, I'll fix the crash by Thursday and share the build here.")),
            phrase(jules, 1104, String(localized: "Great. I'll send the beta invites Friday morning.")),
            phrase(me, 1111, String(localized: "I'll test the build as soon as it's up.")),
            phrase(jules, 1374, String(localized: "Who will monitor the crash reports over the weekend?")),
            phrase(me, 1432, String(localized: "Let's leave that open until we've checked the rota.")),
        ]
        note.recap = Recap(overview: String(localized: "Friday’s beta will go ahead with 50 people from the waitlist. The public release will wait until the sign-in crash is fixed and the new build passes testing."),
                           items: [
                            RecapItem(kind: .decision, body: String(localized: "Keep the first beta to 50 testers."), citation: note.utterances[4].id),
                            RecapItem(kind: .decision, body: String(localized: "Hold the public release until sign-in is stable."), citation: note.utterances[6].id),
                            RecapItem(kind: .action, body: String(localized: "Fix the sign-in crash and share the build."), owner: maya, citation: note.utterances[8].id, due: String(localized: "Thursday")),
                            RecapItem(kind: .action, body: String(localized: "Send the beta invitations."), owner: jules, citation: note.utterances[9].id, due: String(localized: "Friday morning")),
                            RecapItem(kind: .action, body: String(localized: "Test the build once [[p1]] shares it."), owner: me, citation: note.utterances[10].id),
                            RecapItem(kind: .question, body: String(localized: "Who will watch the crash reports over the weekend?"), citation: note.utterances[11].id),
                           ], generatedBy: String(localized: "Example"))
        note.bookmarks = [Bookmark(time: 1000, text: String(localized: "Release decision")), Bookmark(time: 1092, text: String(localized: "Build handoff"))]
        note.notes = String(localized: "Check expired sessions on a fresh install and on an upgrade.\n\nBring the weekend rota to tomorrow’s stand-up.")
        return note
    }

    static func library() -> [Meeting] {
        let fixtures: [(String, String, String, Double, String, String)] = [
            (String(localized: "Design critique"), "Zoom", String(localized: "Design"), 5, String(localized: "We agreed to keep the smaller navigation bar."), String(localized: "Share the revised prototype")),
            (String(localized: "Weekly engineering sync"), "Slack", String(localized: "Engineering"), 24, String(localized: "The search index is ready for a trial run."), String(localized: "Check indexing on a large library")),
            (String(localized: "Summer campaign"), String(localized: "In person"), String(localized: "Launch"), 28, String(localized: "We chose the coastal photographs for the launch."), String(localized: "Send the new crop to the design team")),
            (String(localized: "Onboarding research"), "Google Meet", String(localized: "Design"), 52, String(localized: "Three testers missed the import action on first launch."), String(localized: "Move import next to New recording")),
            (String(localized: "Mobile release review"), "Google Meet", String(localized: "Mobile"), 168, String(localized: "The sign-in issue is the only blocker left."), String(localized: "Reproduce the expired session crash")),
        ]
        return [review()] + fixtures.enumerated().map { n, row in
            var note = Meeting(title: row.0, origin: .sample, appName: row.1, startedAt: .now.addingTimeInterval(-3600 * row.3))
            note.duration = Double([1560, 1844, 1920, 2620, 1640][n])
            let name = note.addSpeaker(name: ["Owen", "Jules", "Clara", "Liv", "Maya Chen"][n])
            let me = note.addSpeaker(isMe: true)
            note.tags = [row.2]
            note.utterances = [
                Utterance(speaker: name, start: 266, end: 274, text: row.4, track: .system),
                Utterance(speaker: me, start: 412, end: 420, text: String(localized: "I'll ") + row.5.lowercased() + ".", track: .microphone),
            ]
            note.recap = Recap(overview: row.4, items: [
                RecapItem(kind: .action, body: row.5, owner: me, citation: note.utterances[1].id, done: n >= 3),
            ], generatedBy: String(localized: "Example"))
            return note
        }
    }
}
