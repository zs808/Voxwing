import FinchEngine
import SwiftUI

extension ModelRequest {
    var phase: String {
        if !running { return error ?? String(localized: "Completed") }
        if firstText != nil { return String(localized: "Receiving text") }
        if reasoningStarted != nil { return String(localized: "Model reasoning") }
        if firstResponse != nil { return String(localized: "Waiting for text") }
        return String(localized: "Waiting for response")
    }

    var title: String {
        let provider = Writer(rawValue: provider.rawValue)?.title ?? provider.rawValue
        if let clip {
            let track = NSLocalizedString(clip.track, comment: "")
            let piece = clip.piece.map { String(format: String(localized: "Part %@"), "\($0 + 1)") + " · " } ?? ""
            return "\(provider) · \(piece)\(track) \(ClockText.time(clip.range.lowerBound))–\(ClockText.time(clip.range.upperBound))"
        }
        return provider + " · " + (audio ? String(localized: "Audio request") : String(localized: "Text request"))
    }

    var diagnostics: [(label: String, value: String)] {
        guard provider == .openAI else { return [] }
        let missing = String(localized: "Not recorded")
        var fields: [(String, String)] = []
        if error != nil {
            fields.append((String(localized: "Error code"), code ?? missing))
            fields.append((String(localized: "Original error (redacted)"), providerMessage ?? missing))
        }
        if requestID != nil || error != nil {
            fields.append(("Request ID", requestID ?? missing))
        }
        return fields
    }

    var diagnosticText: String {
        var lines = [title, started.ISO8601Format()]
        if let status { lines.append("HTTP \(status)") }
        if let error { lines.append(error) }
        return (lines + diagnostics.map { $0.label + "  " + $0.value }).joined(separator: "\n")
    }
}

struct RequestActivityButton: View {
    let journal: RequestJournal
    let open: () -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let active = journal.active
            if let first = active.min(by: { $0.started < $1.started }) {
                let uniform = active.allSatisfy { $0.phase == first.phase }
                let phase = uniform ? first.phase : String(format: String(localized: "%@ active requests"), "\(active.count)")
                Button(action: open) {
                    Label(phase + " · " + ClockText.time(max(0, context.date.timeIntervalSince(first.started))),
                          systemImage: "chart.bar.xaxis").lineLimit(1).monospacedDigit()
                }.buttonStyle(.link).help(String(localized: "AI request details…"))
            }
        }
    }
}

struct RequestDetailsSheet: View {
    let app: Workspace
    let id: UUID
    @Environment(\.dismiss) private var dismiss
    @State private var rows: [ModelRequest] = []
    @State private var failed = false
    @State private var loaded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Label(String(localized: "AI requests"), systemImage: "chart.bar.xaxis").font(.title2.bold())
                Spacer()
                Button(String(localized: "Done")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Hint(String(localized: "Last 200 requests for this meeting. Output includes reasoning. Missing usage is not counted as zero."))
            if failed {
                Text(String(localized: "Could not load request details.")).foregroundStyle(.secondary)
            } else if !loaded {
                ProgressView().controlSize(.small)
            } else if rows.isEmpty {
                ContentUnavailableView(String(localized: "No requests recorded yet"), systemImage: "waveform.path.ecg",
                    description: Text(String(localized: "New requests will appear here. Earlier requests are unavailable.")))
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(rows) { row in
                            RequestDetailRow(row: row, copy: app.copy)
                                .fixedSize(horizontal: false, vertical: true).padding(.vertical, 10)
                            if row.id != rows.last?.id { Divider() }
                        }
                    }.padding(.horizontal, 14)
                }
                .background(.background, in: .rect(cornerRadius: 10))
                .clipShape(.rect(cornerRadius: 10))
            }
            Spacer(minLength: 0)
        }
        .padding(20).frame(width: 650, height: 490)
        .task(id: app.jobIDs[id]) {
            guard let vault = app.vault, !app.screenLocked else { return }
            do {
                repeat {
                    let stored = try await RequestJournal.load(id, vault: vault)
                    try Task.checkCancellation()
                    guard !app.screenLocked else { return }
                    let live = app.session.flatMap { $0.id == id ? $0.journal : nil }
                    let active = (app.requestJournals[id] ?? live)?.active ?? []
                    rows = (active + stored).sorted { $0.started > $1.started }
                    loaded = true
                    guard app.jobs[id] != nil || live != nil else { break }
                    try await Task.sleep(for: .seconds(1))
                } while !Task.isCancelled
            } catch { if !Task.isCancelled { failed = true } }
        }
    }
}

struct RequestDetailRow: View {
    let row: ModelRequest
    let copy: (String) -> Void

    private func duration(_ seconds: Double) -> String {
        String(format: String(localized: "%@ s"), seconds.formatted(.number.precision(.fractionLength(1))))
    }

    private var totals: String {
        var metrics: [String] = []
        if let input = row.input { metrics.append(String(format: String(localized: "Input %@"), input.formatted())) }
        if let output = row.output { metrics.append(String(format: String(localized: "Output %@"), output.formatted())) }
        if let reasoning = row.reasoning { metrics.append(String(format: String(localized: "Reasoning %@"), reasoning.formatted())) }
        if let total = row.total { metrics.append(String(format: String(localized: "Total %@"), total.formatted())) }
        return metrics.isEmpty ? String(localized: "Token usage unavailable") : "Token · " + metrics.joined(separator: "  ")
    }

    var body: some View {
        let fields = row.diagnostics
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: row.running ? "clock" : row.error == nil ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(row.running ? Color.accentColor : row.error == nil ? .green : .orange)
                Text(row.title).font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer()
                Text(duration(row.running ? max(0, Date().timeIntervalSince(row.started)) : row.elapsed)).monospacedDigit()
                if !fields.isEmpty {
                    SmallAction(title: String(localized: "Copy request details"), symbol: "doc.on.doc") {
                        copy(row.diagnosticText)
                    }
                }
            }
            HStack(spacing: 12) {
                Text(row.started.formatted(date: .abbreviated, time: .standard))
                if let status = row.status { Text("HTTP " + String(status)) }
                if let first = row.firstResponse {
                    Text(String(format: String(localized: "Response %@"), duration(first)))
                }
                if let first = row.firstText {
                    Text(String(format: String(localized: "First text %@"), duration(first)))
                }
            }.monospacedDigit().font(.callout).foregroundStyle(.secondary)
            if let upload = row.uploadDuration {
                HStack(spacing: 12) {
                    Text(String(format: String(localized: "Upload %@"), duration(upload)))
                    if let wait = row.afterUpload {
                        Text(String(format: String(localized: "Wait after upload %@"), duration(wait)))
                    }
                }
                .monospacedDigit().font(.callout).foregroundStyle(.secondary)
                .help(String(localized: "First response includes connection and upload. The wait after upload includes network and server time."))
            }
            if let reasoning = row.reasoningStarted {
                Text(String(format: String(localized: "First reasoning event at %@"), duration(reasoning)))
                    .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            }
            if row.error != nil || row.running {
                Text([row.phase, row.provider == .openAI ? nil : row.code].compactMap { $0 }.joined(separator: " · "))
                    .foregroundStyle(row.running ? Color.accentColor : .orange).fixedSize(horizontal: false, vertical: true)
            }
            if !fields.isEmpty {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 5) {
                    ForEach(fields.indices, id: \.self) { index in
                        GridRow(alignment: .firstTextBaseline) {
                            Text(fields[index].label).foregroundStyle(.secondary).fixedSize()
                            let identifier = fields[index].label != String(localized: "Original error (redacted)")
                            Text(verbatim: fields[index].value)
                                .typesettingLanguage(Locale.Language(identifier: "zxx"), isEnabled: identifier)
                                .fontDesign(identifier ? .monospaced : .default)
                                .fixedSize(horizontal: false, vertical: true).lineLimit(nil)
                        }
                    }
                }.font(.callout)
            }
            if !row.running {
                Text(totals).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }.textSelection(.enabled)
    }
}
