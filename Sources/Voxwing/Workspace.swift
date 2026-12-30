import AppKit
import CryptoKit
import FinchEngine
import Observation
import SwiftUI
import UniformTypeIdentifiers

enum Destination: Hashable {
    case library, tasks, calendar, ask, meeting(UUID)
}

enum MeetingTab: String, CaseIterable, Identifiable {
    case summary = "Summary", transcript = "Transcript", notes = "Notes", ask = "Ask"
    var id: String { rawValue }
}

enum CollectionFilter: String, CaseIterable, Identifiable {
    case recent = "Recent", pinned = "Pinned", archive = "Archive"
    var id: String { rawValue }
}

enum SettingsPage: String, CaseIterable, Identifiable {
    case general = "General", recording = "Recording", workflow = "Voice recognition", models = "Speech", intelligence = "Intelligence"
    case privacy = "Privacy", agents = "Agent access", about = "About"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .recording: "record.circle"
        case .workflow: "person.wave.2"
        case .models: "waveform"
        case .intelligence: "sparkles"
        case .privacy: "lock.shield"
        case .agents: "terminal"
        case .about: "info.circle"
        }
    }
}

enum Presentation: Identifiable {
    case organizeLibrary, classifyMeeting(UUID)
    case requestDetails(UUID)
    case joinRecordings([UUID]), splitRecording(UUID, Double?), resume(UUID)
    indirect case confirmRecognition(RecognitionRequest)
    case importRecording(URL), recognitionRoster(UUID), recognition(UUID), enrollVoices(UUID)
    case capture, settings(SettingsPage), speaker(UUID, String, line: UUID? = nil), editLine(UUID, UUID)
    case recap(UUID), editItem(UUID, UUID?), organize(UUID), importTranscript, transcribe(UUID), editRecap(UUID)
    var id: String {
        if case .confirmRecognition(let request) = self { return request.id.uuidString }
        return String(describing: self)
    }
}

enum DestructiveAction: Identifiable {
    case note(UUID), audio(UUID), voice(UUID), model(VoiceModel), retention(AudioLifetime)
    var id: String { String(describing: self) }
    var title: String {
        switch self {
        case .note: String(localized: "Delete this meeting and its recording?")
        case .audio: String(localized: "Delete the saved audio? Your notes and transcript will stay.")
        case .voice: String(localized: "Forget this voice? Existing speaker names will stay.")
        case .model: String(localized: "Remove the downloaded model from this Mac?")
        case .retention: String(localized: "Apply this setting to saved recordings? Expired audio will be deleted permanently.")
        }
    }
}

struct Notice: Identifiable {
    let id = UUID()
    let message: String
}

@MainActor @Observable
final class Workspace {
    let demo: Bool
    @ObservationIgnored private var publishingSavedPreferences = false

    /// Keep an unsuccessful editor draft out of the live workflows. The same
    /// draft can be retried without another edit, or discarded with Cancel.
    func saveTemplates(_ draft: RecapTemplates) throws {
        var updated = preferences
        updated.recapTemplates = draft
        try commitPreferences(updated)
    }

    func setPersonalVoice(_ id: UUID?) throws {
        guard !voiceStorageError, id == nil || knownVoices.contains(where: { $0.id == id }) else {
            throw WorkflowError.edited
        }
        var updated = preferences
        updated.personalVoiceID = id
        try commitPreferences(updated)
    }

    private func commitPreferences(_ updated: Preferences) throws {
        if !demo {
            guard let vault, !screenLocked else { throw WorkflowError.unavailable }
            try updated.save(to: vault)
            settingsPending = false
        }
        publishingSavedPreferences = true
        defer { publishingSavedPreferences = false }
        preferences = updated
    }

    var preferences: Preferences {
        didSet {
            if oldValue.personalVoiceID != preferences.personalVoiceID { refreshPersonalVoice() }
            if !preferences.agentAccess && shareAllMeetings { shareAllMeetings = false }
            if let grant = preferences.automaticCallWorkflow, !grant.matches(preferences) {
                preferences.automaticCallWorkflow = nil
            }
            if oldValue.automaticCallWorkflow != preferences.automaticCallWorkflow {
                for id in automaticWorkflowJobs { cancel(id) }
            }
            guard !demo && hasBooted && oldValue != preferences, let vault else { return }
            do {
                if !publishingSavedPreferences { try preferences.save(to: vault) }
                settingsPending = false
            }
            catch {
                settingsPending = true
                for id in automaticWorkflowJobs { cancel(id) }
                if preferences.autoStart { preferences.autoStart = false }
                if preferences.automaticCallWorkflow != nil { preferences.automaticCallWorkflow = nil }
                notice = Notice(message: String(localized: "Settings couldn’t be saved to your encrypted library. Check disk space and permissions before quitting."))
            }
            preferencesChanged(oldValue)
        }
    }
    var destination: Destination? = .library {
        didSet {
            if oldValue != destination {
                meetingVoiceCache = nil
                player.close()
                tab = .summary
                speakerGroup = .voices
                transcriptVersion = UUID()
                findText = ""
                revealLine = nil
            }
        }
    }
    var tab = MeetingTab.summary
    var speakerGroup = SpeakerGroup.voices
    var query = ""
    var findText = ""
    // Speaker IDs are local to a transcript. Even p1 can refer to a different
    // person after replacing or restoring the transcript of the same meeting.
    private(set) var transcriptVersion = UUID()

    func resetTranscriptView(for id: UUID) {
        guard destination == .meeting(id) else { return }
        transcriptVersion = UUID()
        revealLine = nil
    }

    var filter = CollectionFilter.recent
    var organization = LibraryOrganization()
    var organizationStorageError = false
    let organizationJob = UUID()
    var selectedTag: String?
    var revealLine: UUID?
    var sheet: Presentation?
    var confirmation: DestructiveAction?
    var notice: Notice?
    var banner: String?
    var bannerIcon = "checkmark.circle.fill"
    var launchFailure: String?
    var meetings: [Meeting] = []
    private(set) var personalVoice: PersonalVoice?

    private func refreshPersonalVoice() {
        let current = PersonalVoice(id: preferences.personalVoiceID, directory: knownVoices)
        if current != personalVoice { personalVoice = current }
    }

    var knownVoices: [KnownVoice] = [] {
        didSet {
            refreshPersonalVoice()
            if !knownVoices.sameEnrollments(as: oldValue) { revokeVoiceRequests() }
        }
    }
    @ObservationIgnored var referenceJobs: Set<UUID> = []
    @ObservationIgnored var automaticWorkflowJobs: Set<UUID> = []
    @ObservationIgnored var pendingVoiceSessions: [UUID: LiveSession] = [:]

    func revokeVoiceRequests() {
        if let live = session, live.plan?.references.isEmpty == false { stopDelivery(live) }
        for live in pendingVoiceSessions.values { stopDelivery(live) }
        for id in referenceJobs { cancel(id) }
    }
    var voiceStorageError = false
    @ObservationIgnored var meetingVoiceCache: MeetingVoiceIndex?
    var voiceAudit: VoiceAuditSession?
    var recognition: SpeakerRecognition?
    @ObservationIgnored var pendingRecognition: [UUID: (SpeakerRecognition, Bool)] = [:]
    var busy: [UUID: String] = [:]
    var recognitionPhase: [UUID: SpeakerRecognition.Phase] = [:]
    var voiceComparisonStarted: [UUID: Date] = [:]
    var previews: [UUID: TranscriptPreview] = [:]
    var jobIDs: [UUID: UUID] = [:]
    var requestJournals: [UUID: RequestJournal] = [:]
    var progressText = ""
    var answers: [UUID: [Answer]] = [:]
    var installed: Set<VoiceModel> = []
    var localeList: [String] = []
    var speechStatus: SpeechAssetStatus?
    var installing: String?
    var installProgress: Double = 0
    var applications: [AudioApplication] = []
    var detectionIssue: String?
    var pendingApp: AudioApplication?
    var pendingCalendar: CalendarMeeting?
    var events: [CalendarMeeting] = []
    var session: LiveSession?
    var clockStarted = false
    var agentStatus = false
    // This grant lives only for the current agent session. Never persist it in a meeting.
    var shareAllMeetings = false {
        didSet { if oldValue && !shareAllMeetings { server.disconnectClients() } }
    }
    var shortcutStatus: String?
    var hasBooted = false
    let player = Playback()
    let referencePlayer = VoiceReferencePlayer()
    let voices = VoiceEngine()
    let calendar = MeetingCalendar()
    let libraryChat = UUID()
    @ObservationIgnored var index: LibraryIndex?
    @ObservationIgnored private var pendingRecordingIndex: Set<UUID> = []
    private var recordingSaveRevision = 0
    @ObservationIgnored var vault: NotebookVault?
    @ObservationIgnored var vectors: [UUID: [String: [Float]]] = [:]
    @ObservationIgnored var autosaves: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var jobs: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var installJob: Task<Void, Never>?
    @ObservationIgnored var bannerTask: Task<Void, Never>?
    @ObservationIgnored var detectionTask: Task<Void, Never>?
    @ObservationIgnored var detector = CallDetector()
    @ObservationIgnored var panels = FloatingPanels()
    @ObservationIgnored var shortcuts = ShortcutController()
    @ObservationIgnored var server = AgentBridgeServer()
    @ObservationIgnored var openWindow: (() -> Void)?
    @ObservationIgnored var reminderIDs = Set<String>()
    @ObservationIgnored var sessionGate = SessionGate()
    @ObservationIgnored var dirty = Set<UUID>()
    @ObservationIgnored var settingsPending = false
    @ObservationIgnored var failedRevocations = Set<UUID>()
    var screenLocked: Bool { sessionGate.blocked }

    init(demo: Bool = CommandLine.arguments.contains("--demo")) {
        self.demo = demo
        var options = Preferences()
        if demo {
            options.finishedSetup = true
            options.detectMeetings = false
            options.floatingControls = false
        }
        preferences = options
    }

    var selectedID: UUID? {
        if case .meeting(let id) = destination { return id }
        return nil
    }
    var selected: Meeting? { selectedID.flatMap(meeting) }
    var tags: [String] { Set(meetings.flatMap(\.tags)).sorted() }
    var openActionCount: Int {
        let folded = foldedRecordings
        return meetings.reduce(into: 0) { count, note in
            if !note.archived && !folded.contains(note.id) {
                count += note.recap.items.count { $0.kind == .action && !$0.done }
            }
        }
    }

    var visible: [Meeting] {
        let folded = foldedRecordings
        let eligible = meetings.filter { note in
            if let selectedTag, !note.tags.contains(selectedTag) { return false }
            if folded.contains(note.id) { return filter == .archive }
            switch filter {
            case .recent: return !note.archived
            case .pinned: return note.pinned && !note.archived
            case .archive: return note.archived
            }
        }
        if query.trimmed.isEmpty { return eligible.sorted { $0.startedAt > $1.startedAt } }
        if let result = searchIndex(query) {
            let lookup = Dictionary(uniqueKeysWithValues: eligible.map { ($0.id, $0) })
            return result.compactMap { lookup[$0] }
        }
        return eligible.filter { ($0.title + " " + $0.export(.markdown)).localizedStandardContains(query) }
    }

    // Autosaving an active recording must not tokenize and rewrite the whole
    // growing transcript on every caption. Both search surfaces catch up on
    // demand. Saving the finished or interrupted meeting also updates the index.
    func searchIndex(_ term: String) -> [UUID]? {
        guard let index else { return nil }
        // Refresh an already open search only after autosave coalesces edits.
        // Consuming the pending IDs below must not invalidate the view again.
        _ = recordingSaveRevision
        do {
            for id in pendingRecordingIndex {
                if let note = meeting(id) { try index.update(note) }
            }
            pendingRecordingIndex.removeAll()
            return try index.search(term)
        } catch { return nil }
    }

    func bootstrap() {
        guard !hasBooted else { return }
        launchFailure = nil
        do {
            let root = demo ? URL.temporaryDirectory.appending(path: "VoxwingDemo-" + UUID().uuidString) : Product.supportDirectory
            let key = try demo ? SymmetricKey(size: .bits256) : SecureStore.libraryKey(root: root)
            let storage = try NotebookVault(directory: root, key: key)
            if !demo { preferences = try Preferences.read(from: storage) }
            let read = try storage.load()
            vault = storage
            meetings = demo ? Example.library() : read.meetings
            for i in meetings.indices { meetings[i].discardLegacyUndo() }
            if !demo {
                do { organization = try storage.loadOrganization(LibraryOrganization.self) ?? LibraryOrganization() }
                catch {
                    organizationStorageError = true
                    notice = Notice(message: String(localized: "Could not load meeting groups. Showing meetings by date."))
                }
            }
            if !read.unreadable.isEmpty {
                notice = Notice(message: String(format: String(localized: "%@ saved meeting(s) could not be decrypted. The original files have been preserved."), "\(read.unreadable.count)"))
            }
            do { knownVoices = try storage.loadVoices() }
            catch {
                voiceStorageError = true
                notice = Notice(message: String(localized: "The voice library could not be read. Voice enrollment is disabled to protect existing profiles."))
            }
            index = try? LibraryIndex()
            for i in meetings.indices {
                if meetings[i].state == .interrupted {
                    let recovered = meetings[i].tracks.compactMap { try? AudioFiles.duration(storage.audio($0, for: meetings[i].id)) }
                    if let duration = recovered.max() { meetings[i].duration = duration }
                }
                try? index?.update(meetings[i])
            }
            if demo, let first = meetings.first { destination = .meeting(first.id) }
            hasBooted = true
            if !demo {
                applyRetention()
                configureServices()
                Task { await refreshModels() }
            }
        } catch { launchFailure = error.localizedDescription }
    }

    func activate() {
        openWindow?()
        NSApp.activate(ignoringOtherApps: true)
    }

    func present(_ item: Presentation) {
        activate()
        sheet = item
    }

    func show(_ id: UUID, tab next: MeetingTab = .summary) {
        destination = .meeting(id)
        tab = next
    }

    func goToLine(_ line: Utterance, in note: Meeting) {
        show(note.id, tab: .transcript)
        findText = ""
        revealLine = line.id
        if !note.tracks.isEmpty { play(note, from: line.start) }
    }

    func meeting(_ id: UUID) -> Meeting? { meetings.first { $0.id == id } }

    func setPrivacy(_ id: UUID, local: Bool, share: Bool) {
        guard let index = meetings.firstIndex(where: { $0.id == id }) else { return }
        let note = meetings[index]
        let granting = share && !local
        let revoking = note.shareWithAgents && !granting || local && !note.localOnly
        if local && !note.localOnly {
            if let live = session, live.id == id {
                if live.automaticAppID != nil { live.revoke() }
                else { stopDelivery(live) }
            }
            cancel(id)
            cancel(libraryChat)
            cancel(organizationJob)
        }
        if revoking { server.disconnectClients() }
        meetings[index].localOnly = local
        meetings[index].shareWithAgents = granting
        if !persist(id) {
            if revoking {
                failedRevocations.insert(id)
                preferences.agentAccess = false
                server.stop()
                agentStatus = false
                notice = Notice(message: String(localized: "The privacy change is active in memory but couldn’t be saved. Agent access has stopped. Resolve the storage error and save the meeting before quitting."))
            } else {
                meetings[index].localOnly = note.localOnly
                meetings[index].shareWithAgents = note.shareWithAgents
            }
        }
    }

    func notify(_ message: String, icon: String = "checkmark.circle.fill") {
        bannerTask?.cancel()
        bannerIcon = icon
        banner = message
        bannerTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { self?.banner = nil }
        }
    }

    func report(_ error: Error) {
        if !(error is CancellationError) { notice = Notice(message: error.localizedDescription) }
    }

    @discardableResult
    func insert(_ note: Meeting) -> Bool {
        guard let vault, !meetings.contains(where: { $0.id == note.id }) else { return false }
        do {
            try vault.save(note)
            meetings.insert(note, at: 0)
            try? index?.update(note)
            return true
        } catch { report(error); return false }
    }

    func change(_ id: UUID, delayed: Bool = false, _ update: (inout Meeting) -> Void) {
        guard let i = meetings.firstIndex(where: { $0.id == id }) else { return }
        update(&meetings[i])
        if delayed {
            if autosaves[id] != nil { return }
            autosaves[id] = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(650))
                if !Task.isCancelled { self?.persist(id) }
            }
        } else { persist(id) }
    }

    @discardableResult
    func persist(_ id: UUID) -> Bool {
        autosaves.removeValue(forKey: id)?.cancel()
        guard let note = meeting(id), let vault else { return false }
        do {
            try vault.save(note)
            dirty.remove(id)
            failedRevocations.remove(id)
            if note.state == .recording {
                pendingRecordingIndex.insert(id)
                recordingSaveRevision &+= 1
            } else {
                pendingRecordingIndex.remove(id)
                do { try index?.update(note) } catch { index = nil }
            }
            return true
        } catch { dirty.insert(id); report(error); return false }
    }

    func newNote() {
        var note = Meeting(title: String(localized: "Untitled meeting"), origin: .note)
        note.defaultTitle = true
        if insert(note) { show(note.id, tab: .notes) }
    }

    func addExample() {
        if let existing = meetings.first(where: { $0.origin == .sample }) {
            show(existing.id)
            return
        }
        let note = Example.review()
        if insert(note) { show(note.id) }
    }

    func addBookmark(_ id: UUID, at time: Double, text: String = "") {
        guard let timestamp = meeting(id)?.transcriptTime(time) else { return }
        let marker = Bookmark(time: time, text: text.nonEmpty ?? String(format: String(localized: "Moment at %@"), timestamp))
        change(id) { $0.bookmarks.append(marker) }
        notify(String(format: String(localized: "Saved a bookmark at %@"), timestamp))
    }

    /// Reuse a spelling by hand. Prior labels alone never identify a voice.
    func nameOptions(for note: Meeting, excluding speakerID: String? = nil) -> [String] {
        let named = note.speakers.filter { $0.id != speakerID && !$0.isMe && $0.isIndividual }.compactMap { $0.name.nonEmpty }
        if note.voiceContactIDs != nil {
            let names = named + note.invitees + note.matchingContacts(knownVoices).map(\.name)
            return Set(names.compactMap(\.nonEmpty)).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        }
        var choices = Set((named + note.invitees + knownVoices.map(\.name)).compactMap(\.nonEmpty))
        var recent = Set<String>()
        for meeting in meetings where meeting.id != note.id && !meeting.localOnly &&
            meeting.origin != .sample && meeting.state == .ready {
            for speaker in meeting.speakers where !speaker.isMe && recent.count < 30 {
                if let name = speaker.name.nonEmpty { recent.insert(name) }
            }
            if recent.count == 30 { break }
        }
        choices.formUnion(recent)
        return choices.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    @discardableResult
    func enroll(name: String, vector: [Float], contact: UUID? = nil, department: String = "", reference: Data? = nil,
                evidence: KnownVoice.Evidence? = nil) throws -> UUID? {
        guard let vault, !voiceStorageError, !vector.isEmpty, let name = name.nonEmpty else { return nil }
        var updated = knownVoices
        if let contact, !updated.contains(where: { $0.id == contact && $0.name == name }) { throw WorkflowError.edited }
        guard let id = updated.registerSample(vector, evidence: evidence, reference: reference, owner: contact, name: name,
                                             department: String(department.trimmed.prefix(80)).nonEmpty) else { return nil }
        try vault.saveVoices(updated)
        knownVoices = updated
        notify(String(format: String(localized: "Saved %@’s voice on this Mac."), "\(name)"))
        return id
    }

    func destroy(_ action: DestructiveAction) {
        guard let vault else { return }
        do {
            switch action {
            case .note(let id):
                guard session?.id != id, jobs[id] == nil else { return }
                cancel(libraryChat)
                cancel(organizationJob)
                if player.meetingID == id { player.close() }
                guard !isRecordingSource(id) else { throw RecordingEdit.Failure.inUse }
                try vault.erase(id)
                if shareAllMeetings || meeting(id)?.shareWithAgents == true { server.disconnectClients() }
                clearPendingChanges(id)
                pendingRecordingIndex.remove(id)
                try? index?.delete(id)
                if selectedID == id { destination = .library }
                meetings.removeAll { $0.id == id }
                removeClassification(id)
                vectors[id] = nil
                answers[id] = nil
                answers[libraryChat] = nil
            case .audio(let id):
                guard session?.id != id, jobs[id] == nil else { return }
                try eraseAudio(id)
            case .voice(let id):
                guard !voiceStorageError else { return }
                let updated = knownVoices.filter { $0.id != id }
                try vault.saveVoices(updated)
                knownVoices = updated
                if preferences.personalVoiceID == id { try setPersonalVoice(nil) }
            case .model(let model):
                Task {
                    do {
                        try await voices.remove(model)
                        if model == .parakeet { preferences.parakeet = false }
                        await refreshModels()
                    } catch { report(error) }
                }
            case .retention(let policy):
                preferences.lifetime = policy
                applyRetention()
            }
        } catch { report(error) }
    }

    func eraseAudio(_ id: UUID) throws {
        guard !isRecordingSource(id), meeting(id)?.recordingEdit == nil else { throw RecordingEdit.Failure.inUse }
        if player.meetingID == id { player.close() }
        try vault?.removeAudio(id)
        if meetingVoiceCache?.meetingID == id { meetingVoiceCache = nil }
        if voiceAudit?.source.id == id { clearAudit() }
        vectors[id] = nil
        change(id) {
            $0.tracks = []; $0.audioQuality = nil; $0.splitSuggestion = nil; $0.voiceChecks = nil
            $0.meetingVoiceSamples = nil
        }
    }

    func applyRetention() {
        for note in meetings where note.state == .ready && !note.tracks.isEmpty && busy[note.id] == nil {
            guard !isRecordingSource(note.id), note.recordingEdit == nil, note.splitSuggestion == nil else { continue }
            if let days = preferences.lifetime.days {
                if Date.now.timeIntervalSince(note.audioImportedAt ?? note.startedAt) < Double(days) * 86_400 { continue }
            } else if preferences.lifetime != .onTranscript || note.transcriptComplete != true
                        || note.utterances.isEmpty || !note.warnings.isEmpty || vault?.hasPendingTranscript(note.id) == true { continue }
            guard persist(note.id) else { continue }
            do { try eraseAudio(note.id) } catch { report(error) }
        }
    }

    func play(_ note: Meeting, from offset: Double? = nil, for duration: Double? = nil) {
        guard let vault else { return }
        do {
            try player.load(note, from: vault, preferEnhanced: preferences.workflow.playbackEnhanced)
            player.play(from: offset, for: duration)
            if let error = player.playbackError { report(error) }
        } catch { report(error) }
    }

    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        notify(String(localized: "Copied to the clipboard"))
    }

    func export(_ note: Meeting, format: ExportFormat) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: format.rawValue) ?? .plainText]
        panel.nameFieldStringValue = note.title.replacingOccurrences(of: "/", with: "-") + "." + format.rawValue
        panel.begin { [weak self] result in
            guard result == .OK, let url = panel.url else { return }
            do {
                let text = note.export(format)
                guard !text.isEmpty else { throw IntelligenceFailure.noContent }
                try text.write(to: url, atomically: true, encoding: .utf8)
                self?.notify(String(format: String(localized: "Saved %@"), "\(url.lastPathComponent)"))
            } catch { self?.report(error) }
        }
    }

    func clearPendingChanges(_ id: UUID) {
        dirty.remove(id)
        failedRevocations.remove(id)
        autosaves.removeValue(forKey: id)?.cancel()
    }

    func flushPendingChanges() -> Bool {
        let pending = dirty.union(autosaves.keys)
        if settingsPending, let vault {
            do {
                try preferences.save(to: vault)
                settingsPending = false
            } catch { report(error) }
        }
        var saved = !settingsPending
        for id in pending where !persist(id) {
            dirty.insert(id)
            saved = false
        }
        return saved
    }

    func shutdown() {
        clearAudit()
        meetingVoiceCache = nil
        session?.revoke()
        for live in pendingVoiceSessions.values { live.revoke() }
        installJob?.cancel()
        for job in jobs.values { job.cancel() }
        _ = flushPendingChanges()
        player.close()
        referencePlayer.stop()
        detectionTask?.cancel()
        shortcuts.stop()
        server.stop()
        panels.closeAll()
        if demo, let vault, vault.root.lastPathComponent.hasPrefix("VoxwingDemo-") {
            try? FileManager.default.removeItem(at: vault.root)
        }
    }
}
