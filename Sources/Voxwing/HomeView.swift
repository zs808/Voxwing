import FinchEngine
import SwiftUI

struct HomeView: View {
    @Bindable var app: Workspace

    var body: some View {
        let recent = Array(app.meetings.lazy.filter { !$0.archived }.prefix(6))
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                if !app.preferences.finishedSetup { welcome }
                else {
                    HStack(spacing: 14) {
                        BrandMark(size: 68)
                        VStack(alignment: .leading, spacing: 5) {
                            Text(String(localized: "Your meetings")).font(.largeTitle.bold())
                            Text(Date.now.formatted(.dateTime.weekday(.wide).month(.wide).day()))
                                .font(.title3).foregroundStyle(.secondary)
                        }
                    }
                }
                HStack(spacing: 12) {
                    startAction(String(localized: "Record"), "record.circle", .red) { app.setupRecording() }
                    startAction(String(localized: "Import files"), "square.and.arrow.down", .blue) { app.importPanel() }
                    startAction(String(localized: "Paste text"), "doc.on.clipboard", .teal) { app.sheet = .paste }
                    startAction(String(localized: "New note"), "square.and.pencil", .orange) { app.newNote() }
                }
                if !app.demo {
                    Button(String(localized: "Import and analyze with Astra…"), systemImage: "waveform.and.magnifyingglass") {
                        app.importWithAstra()
                    }.buttonStyle(.link)
                }
                if let event = app.events.first {
                    Heading(text: String(localized: "Up next"), icon: "calendar", color: .red)
                    EventRow(app: app, event: event)
                }
                if recent.isEmpty {
                    SectionSurface {
                        HStack(spacing: 14) {
                            Image(systemName: "person.2.wave.2").font(.largeTitle).foregroundStyle(Wing.brand)
                            VStack(alignment: .leading, spacing: 5) {
                                Text(String(localized: "Try a meeting")).font(.headline)
                                Text(String(localized: "Name a speaker, check a decision or finish a task in a short example."))
                                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer()
                            Button(String(localized: "Open example"), action: app.addExample).buttonStyle(.glass)
                        }
                    }
                    Text(String(localized: "You can also drop audio, movies, text or subtitles anywhere in this window."))
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    Heading(text: String(localized: "Recent meetings"), icon: "clock", color: .blue)
                    VStack(spacing: 0) {
                        ForEach(recent) { note in
                            Button { app.show(note.id) } label: {
                                HStack(spacing: 12) {
                                    SourceBadge(note: note, size: 37)
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(note.title).font(.headline).lineLimit(1)
                                        Text(note.render(note.recap.overview).nonEmpty ?? note.notes.nonEmpty ?? note.displaySource)
                                            .foregroundStyle(.secondary).lineLimit(1)
                                    }
                                    Spacer()
                                    Text(note.startedAt, style: .date).font(.callout).foregroundStyle(.secondary)
                                    Image(systemName: "chevron.right").foregroundStyle(.tertiary).imageScale(.small)
                                }.contentShape(Rectangle()).padding(.vertical, 12)
                            }.buttonStyle(.plain).contextMenu { MeetingMenu(app: app, note: note) }
                            Divider()
                        }
                    }
                }
            }.frame(maxWidth: 820, alignment: .leading).padding(32).frame(maxWidth: .infinity)
        }
    }

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 14) {
                BrandMark(size: 82)
                VStack(alignment: .leading, spacing: 5) {
                    Text(String(localized: "Welcome to Voxwing")).font(.largeTitle.bold())
                    Text(String(localized: "Keep the words, decisions and next steps from each call."))
                        .foregroundStyle(.secondary).font(.title3).fixedSize(horizontal: false, vertical: true)
                }
            }
            SectionSurface(padding: 20) {
                Toggle(String(localized: "Offer to record when a call starts"), isOn: $app.preferences.detectMeetings)
                    .toggleStyle(.switch).font(.headline)
                Text(String(localized: "Voxwing checks which apps use both input and output. It asks before recording. Get everyone’s permission first."))
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Divider()
                Label(String(localized: "Your library stays on this Mac"), systemImage: "lock.shield").font(.headline)
                Text(String(localized: "Start with local excerpts. If Apple speech is already available, you can get live captions too. AI providers and speech downloads are optional."))
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button(String(localized: "Choose a provider…")) { app.sheet = .settings(.intelligence) }.buttonStyle(.link)
                    Spacer()
                    Button(String(localized: "Get started")) { app.preferences.finishedSetup = true }
                        .buttonStyle(.glassProminent).controlSize(.large).keyboardShortcut(.defaultAction)
                }.padding(.top, 4)
            }
        }
    }

    private func startAction(_ name: String, _ symbol: String, _ color: Color, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 10) {
                Image(systemName: symbol).font(.title2).foregroundStyle(color)
                Text(name).font(.body.weight(.medium)).lineLimit(1)
            }.frame(maxWidth: .infinity).padding(.vertical, 16)
                .background(color.opacity(0.075), in: .rect(cornerRadius: 16))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(color.opacity(0.12)))
                .contentShape(.rect(cornerRadius: 16))
        }.buttonStyle(.plain)
    }
}
