import FinchEngine
import Foundation

/// A value-semantic draft. Cancel discards the draft. Saving changes only
/// template settings and leaves other preferences and meeting history alone.
struct RecapTemplates: Equatable {
    enum ID: Hashable {
        case builtIn(NoteTemplate)
        case personal(UUID)

        var style: NoteTemplate {
            if case .builtIn(let value) = self { return value }
            return .custom
        }
    }

    struct Entry: Identifiable, Codable, Equatable {
        let id: UUID
        var name: String
        var prompt: String
    }

    struct Storage: Codable, Equatable {
        var overrides: [String: String] = [:]
        var personal: [Entry] = []
        var preferred: UUID?
    }

    static let builtIns = NoteTemplate.allCases.map(ID.builtIn)
    private(set) var storage: Storage
    private(set) var legacy: String
    var preferred: ID

    init(_ preferences: Preferences) {
        let value = preferences.templateStorage ?? Storage()
        storage = value
        legacy = preferences.instructions
        if preferences.template == .custom, let id = value.preferred {
            preferred = value.personal.contains { $0.id == id } ? .personal(id) : .builtIn(.automatic)
        } else {
            preferred = .builtIn(preferences.template)
        }
    }

    var personal: [ID] { storage.personal.map { .personal($0.id) } }

    func name(_ id: ID) -> String {
        switch id {
        case .builtIn(let style): NSLocalizedString(style.rawValue, comment: "")
        case .personal(let uuid): storage.personal.first { $0.id == uuid }?.name ?? ""
        }
    }

    func prompt(_ id: ID) -> String {
        switch id {
        case .builtIn(.custom): legacy
        case .builtIn(let style): storage.overrides[style.rawValue] ?? style.focus
        case .personal(let uuid): storage.personal.first { $0.id == uuid }?.prompt ?? ""
        }
    }

    func isModified(_ id: ID) -> Bool {
        guard case .builtIn(let style) = id else { return false }
        return style == .custom ? !legacy.isEmpty : storage.overrides[style.rawValue] != nil
    }

    mutating func edit(_ id: ID, text: String) {
        switch id {
        case .builtIn(.custom): legacy = text
        case .builtIn(let style): storage.overrides[style.rawValue] = text == style.focus ? nil : text
        case .personal(let uuid):
            if let i = storage.personal.firstIndex(where: { $0.id == uuid }) { storage.personal[i].prompt = text }
        }
    }

    mutating func restore(_ id: ID) {
        guard case .builtIn(let style) = id else { return }
        if style == .custom { legacy = "" }
        storage.overrides[style.rawValue] = nil
    }

    mutating func rename(_ id: ID, to value: String) {
        guard case .personal(let uuid) = id, let i = storage.personal.firstIndex(where: { $0.id == uuid }) else { return }
        storage.personal[i].name = value
    }

    @discardableResult
    mutating func add(copying original: ID? = nil) -> ID {
        let base = original.map { String(format: String(localized: "%@ copy"), name($0).trimmed) }
            ?? String(localized: "New template")
        var label = base
        var sequence = 2
        while (Self.builtIns + personal).contains(where: { name($0).trimmed.localizedCaseInsensitiveCompare(label) == .orderedSame }) {
            label = "\(base) \(sequence)"
            sequence += 1
        }
        let id = UUID()
        let text = original.map { prompt($0).nonEmpty ?? $0.style.focus } ?? ""
        storage.personal.insert(Entry(id: id, name: label, prompt: text), at: 0)
        return .personal(id)
    }

    mutating func remove(_ id: ID) {
        guard case .personal(let uuid) = id else { return }
        storage.personal.removeAll { $0.id == uuid }
        if preferred == id { preferred = .builtIn(.automatic) }
    }

    func issue(_ id: ID) -> String? {
        if case .personal = id {
            let label = name(id).trimmed
            if label.isEmpty { return String(localized: "Enter a template name.") }
            if (Self.builtIns + personal).contains(where: {
                $0 != id && name($0).trimmed.localizedCaseInsensitiveCompare(label) == .orderedSame
            }) { return String(localized: "This template name is already in use.") }
        }
        if id != .builtIn(.custom), prompt(id).trimmed.isEmpty { return String(localized: "Enter a prompt.") }
        return nil
    }

    func applying(to preferences: inout Preferences) {
        var value = storage
        for i in value.personal.indices { value.personal[i].name = value.personal[i].name.trimmed }
        if case .personal(let id) = preferred { value.preferred = id }
        else { value.preferred = nil }
        preferences.template = preferred.style
        preferences.instructions = legacy
        preferences.templateStorage = value
    }
}

extension Preferences {
    var recapTemplates: RecapTemplates {
        get { RecapTemplates(self) }
        set { newValue.applying(to: &self) }
    }

    func recapOptions(mode: Disclosure, selection: RecapTemplates.ID? = nil, includeNotes: Bool = false,
                      clipSize: Double = 300, generateTitle: Bool = false) -> RecapOptions {
        let library = recapTemplates
        let chosen = selection ?? library.preferred
        let id = (RecapTemplates.builtIns + library.personal).contains(chosen) ? chosen : .builtIn(.automatic)
        let legacy = id == .builtIn(.custom)
        return RecapOptions(mode: mode, template: id.style, custom: legacy ? library.legacy : "",
                            language: language, includeNotes: includeNotes, clipSize: clipSize, generateTitle: generateTitle,
                            focusOverride: legacy ? nil : library.prompt(id))
    }
}
