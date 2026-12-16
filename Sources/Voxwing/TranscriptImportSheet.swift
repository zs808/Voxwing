import FinchEngine
import SwiftUI
import UniformTypeIdentifiers

enum TranscriptInput: Equatable, Sendable {
    case pasted(String)
    case file(URL)

    static let extensions: Set<String> = ["txt", "text", "md", "srt", "vtt"]

    func parse() throws -> Meeting {
        switch self {
        case .pasted(let text):
            return try TextImport.parse(text, title: String(localized: "Pasted transcript"), extension: "txt")
        case .file(let url):
            let ext = url.pathExtension.lowercased()
            guard url.isFileURL, Self.extensions.contains(ext) else { throw TextImport.Failure.noContent }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let info = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard info.isRegularFile == true, (info.fileSize ?? 0) <= 16_000_000 else { throw TextImport.Failure.tooLarge }
            return try TextImport.parse(String(contentsOf: url, encoding: .utf8),
                                        title: url.deletingPathExtension().lastPathComponent, extension: ext)
        }
    }

    @concurrent func preview() async throws -> Meeting {
        try Task.checkCancellation()
        return try parse()
    }
}

struct TranscriptImportSheet: View {
    private struct PreviewKey: Equatable {
        let input: TranscriptInput?
        let selection: Int
    }

    let app: Workspace
    @State private var title = ""
    @State private var date = Date()
    @State private var fromFile = false
    @State private var text = ""
    @State private var file: URL?
    @State private var selection = 0
    @State private var choosing = false
    @State private var summarize: Bool
    @State private var preview: (key: PreviewKey, meeting: Meeting)?
    @State private var problem: String?

    init(app: Workspace, input: TranscriptInput = .pasted("")) {
        self.app = app
        _summarize = State(initialValue: app.preferences.workflow.imported.summarize)
        switch input {
        case .file(let url):
            _file = State(initialValue: url)
            _fromFile = State(initialValue: true)
        case .pasted(let value): _text = State(initialValue: value)
        }
    }

    private var input: TranscriptInput? {
        if fromFile { return file.map(TranscriptInput.file) }
        return text.isEmpty ? nil : .pasted(text)
    }

    private var key: PreviewKey { PreviewKey(input: input, selection: selection) }
    private var parsed: Meeting? { preview?.key == key ? preview?.meeting : nil }

    var body: some View {
        let request = key
        EditorSheet(title: String(localized: "Import transcript"), icon: "text.page",
                    action: String(localized: "Import"), enabled: parsed != nil && title.trimmed.count <= 320,
                    width: 560, commit: save) {
            HStack(spacing: 12) {
                TextField(String(localized: "Meeting title"), text: $title,
                          prompt: Text(fromFile ? file?.deletingPathExtension().lastPathComponent ?? String(localized: "Meeting title")
                                       : String(localized: "Meeting title")))
                    .textFieldStyle(.roundedBorder)
                DatePicker(String(localized: "Meeting date"), selection: $date, displayedComponents: .date).fixedSize()
            }
            Picker(String(localized: "Transcript source"), selection: $fromFile) {
                Text(String(localized: "Paste text")).tag(false)
                Text(String(localized: "From a file")).tag(true)
            }.pickerStyle(.segmented).labelsHidden()
            if fromFile {
                fileCard
            } else {
                EditorBox(text: $text, hint: String(localized: "Maya\n10:32:26\nLet’s review the timeline.\n\nJules\n10:32:44\nI’ll share the plan."), height: 202)
            }
            status
            Toggle(String(localized: "Generate a summary on this Mac"), isOn: $summarize)
                .toggleStyle(.switch).controlSize(.small)
        }
        .fileImporter(isPresented: $choosing,
                      allowedContentTypes: [.plainText] + TranscriptInput.extensions.compactMap { UTType(filenameExtension: $0) }) { result in
            do {
                file = try result.get()
                selection += 1 // Re-read an edited file even when the URL is unchanged.
            } catch {
                preview = nil
                problem = error.localizedDescription
            }
        }
        .task(id: request) {
            preview = nil
            problem = nil
            guard let source = request.input else { return }
            do {
                if case .pasted = source { try await Task.sleep(for: .milliseconds(180)) }
                let meeting = try await source.preview()
                try Task.checkCancellation()
                preview = (request, meeting)
            } catch {
                if !Task.isCancelled { problem = error.localizedDescription }
            }
        }
    }

    private var fileCard: some View {
        VStack(spacing: 12) {
            Image(systemName: "doc.text").font(.largeTitle).foregroundStyle(.tint)
            Text(file?.lastPathComponent ?? "TXT · MD · SRT · WebVTT")
                .lineLimit(1).truncationMode(.middle)
            Button(String(localized: "Choose file…")) { choosing = true }.buttonStyle(.glass)
            if let note = parsed, let first = note.utterances.first {
                Text(note.label(first.speaker) + " · " + first.text).font(.callout).foregroundStyle(.secondary)
                    .lineLimit(2).multilineTextAlignment(.center)
            }
        }
        .padding(.horizontal, 20).frame(maxWidth: .infinity).frame(height: 220)
        .background(.background, in: .rect(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(.quaternary))
    }

    @ViewBuilder private var status: some View {
        if let problem {
            Label(problem, systemImage: "exclamationmark.circle").foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        } else if title.trimmed.count > 320 {
            Text(String(localized: "Use a title of 320 characters or fewer.")).foregroundStyle(.orange)
        } else if let note = parsed {
            HStack(spacing: 14) {
                Label(String(format: String(localized: "%@ turns"), note.utterances.count.formatted()), systemImage: "text.alignleft")
                if note.speakers.contains(where: { !$0.name.isEmpty }) {
                    Label(String(format: String(localized: "%@ speaker labels"), note.speakers.count.formatted()), systemImage: "person.2")
                }
                Spacer(minLength: 0)
                if let first = note.utterances.first, note.duration > 0 || note.transcriptClockStart != nil {
                    Text(note.transcriptTime(first.start) + " – " + note.transcriptTime(note.duration)).monospacedDigit()
                }
            }.font(.callout).foregroundStyle(.secondary)
        } else if input != nil {
            ProgressView(String(localized: "Reading transcript…")).controlSize(.small)
        } else {
            Text(String(localized: "No recording needed. Paste speaker, time and speech on separate lines, or use Name: speech."))
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func save() {
        guard let parsed, title.trimmed.count <= 320 else { return }
        if app.saveTranscript(parsed, title: title, date: date, summarizeOnImport: summarize) {
            app.sheet = nil
        }
    }
}
