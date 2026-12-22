import FinchEngine
import SwiftUI

enum Wing {
    static let brand = LinearGradient(colors: [Color(red: 0.02, green: 0.75, blue: 0.84), .blue, .indigo],
                                      startPoint: .topLeading, endPoint: .bottomTrailing)
    static let colors: [Color] = [.purple, .teal, .orange, .pink, .indigo, .green, .brown, .mint]
    static func color(_ speaker: Speaker) -> Color {
        if speaker.isMe { return .blue }
        return colors[speaker.color % colors.count]
    }
}

extension Meeting {
    var symbol: String {
        if state == .recording { return "record.circle.fill" }
        if state == .interrupted { return "exclamationmark.triangle.fill" }
        if origin == .note { return "note.text" }
        if origin == .imported { return tracks.isEmpty && !utterances.isEmpty ? "text.page" : "waveform" }
        if origin == .room || appName == String(localized: "In person") { return "person.2.fill" }
        let lower = appName.lowercased()
        if lower.contains("slack") { return "headphones" }
        if lower.contains("face") { return "video.fill" }
        return "video.fill"
    }

    var tint: Color {
        if state == .recording { return .red }
        if state == .interrupted { return .orange }
        if origin == .note { return .orange }
        if origin == .imported { return .indigo }
        if origin == .room || appName == String(localized: "In person") { return .teal }
        if appName.lowercased().contains("slack") { return .purple }
        if appName.lowercased().contains("meet") { return .green }
        return .blue
    }

    var displaySource: String {
        if !appName.isEmpty { return appName }
        return switch origin {
        case .call: String(localized: "Call")
        case .room: String(localized: "In person")
        case .imported: String(localized: "Imported")
        case .note: String(localized: "Note")
        case .sample: String(localized: "Example")
        }
    }

    var shortDuration: String {
        if duration == 0 { return "" }
        if duration < 60 { return String(format: String(localized: "%@ sec"), "\(Int(duration))") }
        return Duration.seconds(duration).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
    }
}

struct BrandMark: View {
    var size: CGFloat = 40
    var body: some View {
        Image(nsImage: NSApp.applicationIconImage).resizable().interpolation(.high)
            .frame(width: size, height: size).accessibilityHidden(true)
    }
}

struct SourceBadge: View {
    let note: Meeting
    var size: CGFloat = 32
    var body: some View {
        Image(systemName: note.symbol).font(.system(size: size * 0.43, weight: .semibold))
            .foregroundStyle(note.tint)
            .frame(width: size, height: size)
            .background(note.tint.opacity(0.13), in: .rect(cornerRadius: size * 0.31))
            .overlay(RoundedRectangle(cornerRadius: size * 0.31).stroke(note.tint.opacity(0.12)))
            .accessibilityLabel(note.displaySource)
    }
}

struct Heading: View {
    let text: String
    let icon: String
    var color: Color = .secondary
    var body: some View {
        Label { Text(text).font(.headline) } icon: {
            Image(systemName: icon).foregroundStyle(color).fontWeight(.semibold)
        }
        .accessibilityAddTraits(.isHeader)
    }
}

struct SectionSurface<Content: View>: View {
    var padding: CGFloat = 18
    @ViewBuilder var content: () -> Content
    var body: some View {
        VStack(alignment: .leading, spacing: 13) { content() }
            .frame(maxWidth: .infinity, alignment: .leading).padding(padding)
            .background(.background.secondary.opacity(0.68), in: .rect(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18).stroke(.quaternary.opacity(0.6)))
    }
}

struct SpeakerButton: View {
    let note: Meeting
    let id: String
    let app: Workspace
    var compact = false
    var line: UUID?
    var detail: String?

    var body: some View {
        if let speaker = note.speaker(id) {
            let color = speaker.isNoise ? Color.secondary : Wing.color(speaker)
            Button {
                app.sheet = .speaker(note.id, speaker.id, line: line)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: speaker.isMixed ? "person.2.fill" : speaker.isNoise ? "speaker.slash.fill" : speaker.needsName ? "person.crop.circle.badge.questionmark" : "person.fill")
                        .foregroundStyle(color)
                    Text(speaker.needsName ? speaker.suggestedName.map { String($0.prefix(14)) + " ?" } ?? speaker.label : speaker.label)
                        .lineLimit(1)
                    if !speaker.isMe, speaker.belongsToMe(app.personalVoice) {
                        Text(String(localized: "Me")).foregroundStyle(color)
                    }
                    if !compact { Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold)).foregroundStyle(.secondary) }
                }
                .font(.system(size: compact ? 11 : 12, weight: .semibold))
                .padding(.horizontal, compact ? 7 : 9).frame(height: compact ? 22 : 25)
                .background(color.opacity(0.13), in: .capsule)
                .overlay(Capsule().strokeBorder(color.opacity(speaker.needsName ? 0.6 : 0.14), style: StrokeStyle(lineWidth: 1, dash: speaker.needsName ? [3, 2] : [])))
            }
            .buttonStyle(.plain)
            .fixedSize(horizontal: true, vertical: false)
            .help([detail, speaker.isMixed ? String(localized: "Keep these turns in recaps. The model considers each turn in context.")
                   : speaker.isNoise ? String(localized: "Restore as speaker")
                   : speaker.suggestionReason ?? String(format: String(localized: "Name or merge %@"), "\(speaker.label)")]
                .compactMap { $0 }.joined(separator: "\n"))
            .disabled(note.state == .recording || app.busy[note.id] != nil)
        }
    }
}

struct SmallAction: View {
    let title: String
    let symbol: String
    var tint: Color = .secondary
    let perform: () -> Void
    var body: some View {
        Button(title, systemImage: symbol, action: perform)
            .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(tint)
            .frame(width: 26, height: 26).contentShape(Rectangle()).help(title)
    }
}

struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    private func flow(_ subviews: Subviews, width: CGFloat) -> ([CGPoint], CGSize) {
        var positions: [CGPoint] = []
        var x: CGFloat = 0, y: CGFloat = 0, h: CGFloat = 0, w: CGFloat = 0
        for child in subviews {
            let size = child.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > width { y += h + spacing; x = 0; h = 0 }
            positions.append(CGPoint(x: x, y: y))
            w = max(w, x + size.width)
            x += size.width + spacing
            h = max(h, size.height)
        }
        return (positions, CGSize(width: w, height: y + h))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        flow(subviews, width: proposal.width ?? .infinity).1
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let positions = flow(subviews, width: bounds.width).0
        for (child, position) in zip(subviews, positions) {
            child.place(at: .init(x: bounds.minX + position.x, y: bounds.minY + position.y), anchor: .topLeading, proposal: .unspecified)
        }
    }
}

struct BannerView: View {
    var text: String
    var icon: String
    var body: some View {
        Label(text, systemImage: icon).font(.callout.weight(.medium))
            .padding(.horizontal, 18).padding(.vertical, 11)
            .glassEffect(.regular, in: .capsule).shadow(color: .black.opacity(0.10), radius: 8, y: 3)
            .allowsHitTesting(false)
    }
}
