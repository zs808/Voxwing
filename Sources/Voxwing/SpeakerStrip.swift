import FinchEngine
import SwiftUI

struct SpeakerStrip: View {
    let app: Workspace
    let note: Meeting
    let activity: SpeakerActivity
    @Binding var group: SpeakerGroup
    @State private var batch: Batch?

    private struct Batch {
        let source: Meeting
        let ids: Set<String>
        let mark: Bool
        var title: String {
            String(format: mark ? String(localized: "Mark %@ occasional speakers as noise?")
                          : String(localized: "Restore %@ speakers?"), ids.count.formatted())
        }
    }

    private var explanation: String {
        String(localized: "Occasional speakers have at most two turns totaling under 15 seconds. You can listen to and restore speakers from Noise.")
    }

    var body: some View {
        let people = activity.members(group)
        HStack(spacing: 10) {
            if activity.groups.count > 1 {
                ViewThatFits(in: .horizontal) {
                    picker.pickerStyle(.segmented).fixedSize()
                    picker.pickerStyle(.menu).fixedSize()
                }
                .controlSize(.small)
                .help(explanation)
            }
            ScrollView(.horizontal) {
                LazyHStack(spacing: 7) {
                    ForEach(people) { person in
                        SpeakerButton(note: note, id: person.id, app: app, detail: activity.stats[person.id]?.detail)
                            .contextMenu {
                                MixedAction(app: app, note: note, speaker: person)
                                NoiseAction(app: app, note: note, speaker: person)
                            }
                    }
                    if group == .voices && people.isEmpty && activity.count(.pending) > 0 {
                        Text(String(localized: "No confirmed speakers yet. See Pending review."))
                            .font(.caption).foregroundStyle(.secondary)
                    } else if group == .short || (people.isEmpty && !activity.shorts.isEmpty && group != .noise) {
                        Text(String(localized: "Short turns stay in the recap. Click a turn to assign its speaker."))
                            .font(.caption).foregroundStyle(.secondary)
                    } else if people.isEmpty {
                        Text(String(localized: "All speakers are marked as noise."))
                            .font(.caption).foregroundStyle(.secondary)
                    } else if group == .voices && people.contains(where: \.needsName) && activity.active && app.busy[note.id] == nil {
                        Text(String(localized: "Click a speaker to name them")).font(.caption).foregroundStyle(.secondary).padding(.leading, 3)
                    }
                }.padding(.vertical, 1)
            }
            .frame(minWidth: 115).frame(height: 28)
            .scrollIndicators(.hidden)
            .id(GroupSelection(meeting: note.id, group: group))
            if group == .brief || group == .noise {
                let mark = group == .brief
                let ids = mark ? activity.batchCandidates : people.map(\.id)
                if ids.count > 1 {
                    SmallAction(title: mark ? String(localized: "Mark unnamed occasional speakers as noise…")
                                : String(localized: "Restore all speakers marked as noise…"),
                                symbol: mark ? "speaker.slash" : "arrow.uturn.backward") {
                        batch = Batch(source: note, ids: Set(ids), mark: mark)
                    }.disabled(app.busy[note.id] != nil)
                }
            }
        }
        .onChange(of: note.id) { _, _ in batch = nil }
        .confirmationDialog(batch?.title ?? "", isPresented: Binding(get: { batch != nil }, set: { if !$0 { batch = nil } }),
                            titleVisibility: .visible, presenting: batch) { request in
            Button(request.mark ? String(localized: "Mark as noise") : String(localized: "Restore as speaker")) {
                app.markNoise(request.mark, speakers: request.ids, in: request.source)
            }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: { request in
            if request.mark {
                Text(String(localized: "Only unnamed, unedited occasional speakers without name suggestions are included. Your own label is kept. The original transcript is preserved."))
            } else {
                Text(String(localized: "These speakers will be shown again and included in future text recaps."))
            }
        }
    }

    private var picker: some View {
        Picker(String(localized: "Filter speakers by activity"), selection: $group) {
            ForEach(activity.groups, id: \.self) { option in
                Text(activity.label(option)).tag(option)
            }
        }.labelsHidden()
    }

    private struct GroupSelection: Hashable {
        let meeting: UUID
        let group: SpeakerGroup
    }
}
