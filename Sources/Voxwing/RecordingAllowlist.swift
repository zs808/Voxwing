import AppKit
import FinchEngine
import SwiftUI
import UniformTypeIdentifiers

struct RecordingAllowlist: View {
    @Bindable var app: Workspace
    @Environment(\.dismiss) private var dismiss
    @State private var custom = ""
    @State private var invalidApp = false

    private let suggested = [
        ("com.tencent.meeting", String(localized: "Tencent Meeting")),
        ("com.electron.lark", String(localized: "Feishu (Lark)")),
        ("com.alibaba.dingtalkmac", String(localized: "DingTalk")),
        ("com.tencent.weworkmac", String(localized: "WeCom")),
        ("com.tencent.xinwechat", String(localized: "WeChat"))
    ]

    private var otherIDs: [String] {
        app.preferences.automaticApps.subtracting(suggested.map(\.0)).sorted()
    }

    private func binding(_ id: String) -> Binding<Bool> {
        Binding(get: { app.preferences.automaticApps.contains(id) }, set: { enabled in
            if enabled { app.preferences.automaticApps.insert(id) }
            else { app.preferences.automaticApps.remove(id) }
        })
    }

    private func row(_ id: String, _ name: String) -> some View {
        Toggle(isOn: binding(id)) {
            HStack {
                Text(name).lineLimit(1).truncationMode(.middle).help(id)
                Spacer()
                if app.preferences.exclusions.contains(where: { $0.lowercased() == id }) {
                    Text(String(localized: "Ignored")).foregroundStyle(.secondary)
                }
            }
        }.toggleStyle(.checkbox)
    }

    private func chooseApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        guard panel.runModal() == .OK else { return }
        guard let url = panel.url, let id = Bundle(url: url)?.bundleIdentifier, !id.isEmpty else {
            invalidApp = true
            return
        }
        app.preferences.automaticApps.insert(id)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(String(localized: "Automatic recording allowlist")).font(.title2.bold())
            Hint(String(localized: "Only selected apps can start recording after the countdown. Ignored apps always take priority. Changes take effect immediately."))
            List {
                ForEach(suggested, id: \.0) { id, name in row(id, name) }
                if !otherIDs.isEmpty {
                    Section(String(localized: "Other allowed apps")) {
                        ForEach(otherIDs, id: \.self) { id in row(id, id) }
                    }
                }
            }.listStyle(.inset).clipShape(RoundedRectangle(cornerRadius: 8))
            HStack {
                Button(String(localized: "Choose app…")) { chooseApp() }
                TextField(String(localized: "Bundle ID"), text: $custom, prompt: Text("com.example.app"))
                Button(String(localized: "Add")) {
                    app.preferences.automaticApps.insert(custom.trimmed)
                    custom = ""
                }.disabled(custom.trimmed.range(of: #"^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$"#, options: .regularExpression) == nil)
            }
            HStack {
                Button(String(localized: "Clear selection")) { app.preferences.automaticApps = [] }
                    .disabled(app.preferences.automaticApps.isEmpty)
                Spacer()
                Button(String(localized: "Done")) { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 520, height: 460)
        .alert(String(localized: "Could not read the app’s bundle ID."), isPresented: $invalidApp) {}
    }
}
