import CryptoKit
import FinchEngine
import Foundation
import Security

enum SecureStore {
    enum Failure: LocalizedError {
        case missing, invalid, keychain(OSStatus)
        var errorDescription: String? {
            switch self {
            case .missing: String(localized: "The original library key is unavailable. Unlock your login keychain and retry. Existing notes were left untouched.")
            case .invalid: String(localized: "The library key could not be read. Existing notes were left untouched.")
            case .keychain(let status):
                (SecCopyErrorMessageString(status, nil) as String?) ?? String(format: String(localized: "The login keychain is unavailable (%@)."), "\(status)")
            }
        }
    }

    static func account(provider: String, address: String) -> String {
        let digest = SHA256.hash(data: Data(address.utf8)).map { String(format: "%02x", $0) }.joined()
        return "\(provider)-\(digest)"
    }

    static func libraryKey(root: URL) throws -> SymmetricKey {
        let id = "notebook.v1"
        if let data = try read(id) {
            guard data.count == 32 else { throw Failure.invalid }
            return SymmetricKey(data: data)
        }
        let folder = root.appending(path: String(localized: "Meetings"))
        let manager = FileManager.default
        if manager.fileExists(atPath: folder.path) {
            let entries = try manager.contentsOfDirectory(atPath: folder.path)
            if entries.contains(where: { UUID(uuidString: $0) != nil }) { throw Failure.missing }
        }
        if manager.fileExists(atPath: root.appending(path: "Voices.v1").path) { throw Failure.missing }
        if manager.fileExists(atPath: root.appending(path: "Settings.v1").path) { throw Failure.missing }
        let key = SymmetricKey(size: .bits256)
        let data = key.withUnsafeBytes { Data($0) }
        try add(id, data: data)
        return key
    }

    static func readString(_ account: String) throws -> String {
        guard let data = try read(account) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    static func setString(_ value: String, account: String) throws {
        let item = query(account)
        if value.isEmpty {
            let status = SecItemDelete(item as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure.keychain(status) }
            return
        }
        let data = Data(value.utf8)
        let status = SecItemUpdate(item as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound { try add(account, data: data) }
        else if status != errSecSuccess { throw Failure.keychain(status) }
    }

    private static func query(_ id: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: Product.bundleID,
         kSecAttrAccount as String: id, kSecAttrSynchronizable as String: false]
    }

    private static func read(_ account: String) throws -> Data? {
        var request = query(account)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw Failure.keychain(status) }
        guard let data = item as? Data else { throw Failure.invalid }
        return data
    }

    private static func add(_ id: String, data: Data) throws {
        var entry = query(id)
        entry[kSecAttrLabel as String] = id == "notebook.v1" ? "Voxwing notebook key" : "Voxwing provider key"
        entry[kSecValueData as String] = data
        let status = SecItemAdd(entry as CFDictionary, nil)
        guard status == errSecSuccess else { throw Failure.keychain(status) }
    }
}
