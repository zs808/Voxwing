import CryptoKit
import Foundation

public enum VoiceError: LocalizedError, Equatable, Sendable {
    case notInstalled(VoiceModel)
    case integrity(VoiceModel)
    case busy(VoiceModel)
    case invalidAudio
    case unsafeDirectory
    case download(Int)

    public var errorDescription: String? {
        switch self {
        case .notInstalled(.speakers): String(localized: "Install speaker recognition in Settings first.")
        case .notInstalled(.parakeet): String(localized: "Install Parakeet in Settings first.")
        case .notInstalled(.turnReview): String(localized: "Install voice review in Settings → Voice recognition → Recognition settings.")
        case .invalidAudio: String(localized: "Choose a readable local audio file.")
        case .integrity: String(localized: "The model files failed verification. Please reinstall the model.")
        case .busy: String(localized: "This model is already in use. Try again when the current operation finishes.")
        case .unsafeDirectory: String(localized: "The model folder looks unfamiliar. No files were replaced or removed.")
        case .download(let status): String(format: String(localized: "The model server returned HTTP %@. Try the download again."), "\(status)")
        }
    }
}

struct ModelStore: Sendable {
    typealias Fetch = @Sendable (URL, @escaping @Sendable (Int64) -> Void) async throws -> URL
    private let root: URL
    private let fetch: Fetch

    init(root: URL? = nil) {
        let directory = root ?? URL.applicationSupportDirectory.appending(path: "Voxwing/Models", directoryHint: .isDirectory)
        self.init(root: directory, fetch: ModelDownload.fetch)
    }

    init(root: URL, fetch: @escaping Fetch) {
        self.root = root
        self.fetch = fetch
    }

    private var files: FileManager { .default }
    private let marker = ".voxwing-model"

    private func isDirectory(_ path: URL) -> Bool {
        (try? files.attributesOfItem(atPath: path.path)[.type] as? FileAttributeType) == .typeDirectory
    }

    func directory(_ model: VoiceModel) -> URL {
        root.appending(path: model.rawValue, directoryHint: .isDirectory)
    }

    func isInstalled(_ model: VoiceModel, _ manifest: ModelManifest) -> Bool {
        let target = directory(model)
        guard root.isFileURL, ownedRevision(model) == manifest.revision else { return false }
        return manifest.files.allSatisfy { asset in
            let url = target.appending(path: asset.name)
            let attributes = try? files.attributesOfItem(atPath: url.path)
            return attributes?[.type] as? FileAttributeType == .typeRegular
                && (attributes?[.size] as? NSNumber)?.int64Value == asset.size
        }
    }

    /// Check weights immediately before opening them, even on a previously verified install.
    func verifiedDirectory(_ model: VoiceModel, _ manifest: ModelManifest) throws -> URL {
        guard isInstalled(model, manifest) else { throw VoiceError.notInstalled(model) }
        let target = directory(model)
        for asset in manifest.files {
            try verify(target.appending(path: asset.name), as: asset, for: model)
        }
        return target
    }

    func install(
        _ model: VoiceModel, _ manifest: ModelManifest, progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        try Task.checkCancellation()
        guard root.isFileURL, !files.fileExists(atPath: root.path) || isDirectory(root) else {
            throw VoiceError.unsafeDirectory
        }
        progress(0)
        if (try? verifiedDirectory(model, manifest)) != nil {
            progress(1)
            return
        }

        try Task.checkCancellation()
        let target = directory(model)
        if files.fileExists(atPath: target.path), ownedRevision(model) == nil { throw VoiceError.unsafeDirectory }
        let stage = root.appending(path: ".install-\(UUID().uuidString)", directoryHint: .isDirectory)
        try files.createDirectory(at: stage, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: stage) }

        let total = manifest.downloadBytes
        var completed: Int64 = 0
        for asset in manifest.files {
            try Task.checkCancellation()
            let base = model == .turnReview
                ? "https://github.com/k2-fsa/sherpa-onnx/releases/download/speaker-recongition-models"
                : "https://huggingface.co/\(manifest.repository)/resolve/\(manifest.revision)"
            guard let url = URL(string: "\(base)/\(asset.name)")
            else { throw URLError(.badURL) }
            let prior = completed
            let temporary = try await fetch(url) { written in
                let received = prior + min(asset.size, max(0, written))
                progress(0.99 * Double(received) / Double(total))
            }
            defer { try? files.removeItem(at: temporary) }
            try verify(temporary, as: asset, for: model)
            let destination = stage.appending(path: asset.name)
            try files.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try files.moveItem(at: temporary, to: destination)
            completed += asset.size
            progress(0.99 * Double(completed) / Double(total))
        }

        try Data(manifest.revision.utf8).write(to: stage.appending(path: marker))
        try Task.checkCancellation()
        if files.fileExists(atPath: target.path) {
            guard ownedRevision(model) != nil else { throw VoiceError.unsafeDirectory }
            _ = try files.replaceItemAt(target, withItemAt: stage, options: .usingNewMetadataOnly)
        } else {
            try files.moveItem(at: stage, to: target)
        }
        progress(1)
    }

    func remove(_ model: VoiceModel) throws {
        guard root.isFileURL else { throw VoiceError.unsafeDirectory }
        let target = directory(model)
        guard files.fileExists(atPath: target.path) else { return }
        guard ownedRevision(model) != nil else { throw VoiceError.unsafeDirectory }
        try files.removeItem(at: target)
    }

    private func ownedRevision(_ model: VoiceModel) -> String? {
        let target = directory(model)
        let stamp = target.appending(path: marker)
        guard isDirectory(root), isDirectory(target),
            let attributes = try? files.attributesOfItem(atPath: stamp.path),
            attributes[.type] as? FileAttributeType == .typeRegular,
            (attributes[.size] as? NSNumber)?.intValue == 40,
            let revision = try? String(contentsOf: stamp, encoding: .ascii),
            revision.allSatisfy(\.isHexDigit)
        else { return nil }
        return revision
    }

    func verify(_ url: URL, as asset: ModelFile, for model: VoiceModel) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var digest = SHA256()
        var bytes = 0
        while let chunk = try handle.read(upToCount: 4 * 1024 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            bytes += chunk.count
            digest.update(data: chunk)
        }
        let hash = digest.finalize().map { String(format: "%02x", $0) }.joined()
        guard bytes == asset.size, hash == asset.sha256 else { throw VoiceError.integrity(model) }
    }
}
