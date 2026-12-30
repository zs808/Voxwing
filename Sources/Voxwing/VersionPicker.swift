import FinchEngine
import SwiftUI

struct VersionPicker: View {
    let app: Workspace
    let note: Meeting

    var body: some View {
        Menu {
            Label("V\(note.versionNumber) · \(title(note.currentKind))", systemImage: "checkmark")
            ForEach((note.versions ?? []).sorted { $0.id > $1.id }) { version in
                Button {
                    update(version.id)
                } label: {
                    let date = version.date ?? note.startedAt
                    Text("V\(version.id) · \(title(version.kind)) · \(date.formatted(date: .abbreviated, time: .shortened))")
                }
            }
            Divider()
            Button(String(localized: "Create new version"), systemImage: "plus") { update(nil) }
        } label: {
            Label("\(String(localized: "Version")) V\(note.versionNumber)", systemImage: "clock.arrow.circlepath")
        }
        .menuStyle(.borderlessButton).controlSize(.small)
        .padding(.horizontal, 9).padding(.vertical, 5).background(.quaternary, in: Capsule())
        .disabled(app.busy[note.id] != nil || app.screenLocked || app.dirty.contains(note.id))
        .help(String(localized: "Switch title, transcript, speakers and summary. Your current version is kept."))
    }

    private func title(_ kind: Meeting.Version.Kind) -> String {
        switch kind {
        case .original: String(localized: "Initial version")
        case .transcript: String(localized: "Transcription")
        case .voices: String(localized: "Identify speakers")
        case .summary: String(localized: "Summary")
        case .manual: String(localized: "Manual version")
        }
    }

    private func update(_ number: Int?) {
        guard app.jobs[note.id] == nil else { return }
        do {
            var next = note
            if let number { try next.selectVersion(number) } else { try next.beginVersion(.manual) }
            try app.commitGrouping(next, replacing: note)
            app.meetingVoiceCache = nil
            app.clearAudit()
        } catch { app.report(error) }
    }
}
