import Foundation
import LocalAuthentication
import Security

struct AIKeychain {
    // This batch never queries the service used by the preceding build.
    static let service = "local.yingjian.editor.stage7b2.ai"
    private static let interactionLock = NSLock()
    private static let unavailable = AIError("KEYCHAIN", "无法使用本应用的钥匙串，请解锁后重试。")
    private static let invalidBinding = AIError("KEYCHAIN", "密钥与当前档案不匹配，请恢复档案后重试。")

    struct Binding: Codable, Equatable {
        let id: String
        let kind: String
        let baseURL: String
        let account: String

        init(_ profile: AIProfile, reference: String) {
            id = profile.id
            kind = profile.kind
            baseURL = profile.baseURL
            // A reference copied to another profile cannot select the original item.
            account = "\(id):\(reference)"
        }
    }

    private struct Item: Codable {
        let binding: Binding
        let secret: String
    }

    // An explicit keychain also lets isolated tests use a disposable local keychain.
    private let keychain: SecKeychain?

    init(keychain: SecKeychain? = nil) {
        self.keychain = keychain
    }

    static func valid(_ secret: String) -> Bool {
        (1...4096).contains(secret.utf8.count) && secret.utf8.allSatisfy { (33...126).contains($0) }
    }

    func secret(for binding: Binding) throws -> String? {
        try withQuery(for: binding) { _, query in try read(binding, query: query)?.secret }
    }

    func save(_ secret: String, for binding: Binding) throws {
        try withQuery(for: binding) { keychain, query in
            guard Self.valid(secret), let bytes = try? JSONEncoder().encode(Item(binding: binding, secret: secret))
            else { throw Self.unavailable }
            if try read(binding, query: query) != nil {
                guard SecItemUpdate(query as CFDictionary, [kSecValueData as String: bytes] as CFDictionary)
                        == errSecSuccess else { throw Self.unavailable }
                return
            }
            var item = query
            item.removeValue(forKey: kSecMatchSearchList as String)
            if let keychain { item[kSecUseKeychain as String] = keychain }
            item[kSecValueData as String] = bytes
            // A duplicate is never overwritten without first checking its binding.
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw Self.unavailable }
        }
    }

    func delete(_ binding: Binding) throws {
        try withQuery(for: binding) { _, query in
            guard try read(binding, query: query) != nil else { return }
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw Self.unavailable }
        }
    }

    private func withQuery<T>(for binding: Binding, _ body: (SecKeychain?, [String: Any]) throws -> T) throws -> T {
        // The file-based Keychain used by the ad-hoc signed app may ignore
        // LAContext for a locked SecItemAdd. Suppress its legacy prompt while
        // leaving the caller’s previous setting in place outside this operation.
        Self.interactionLock.lock()
        defer { Self.interactionLock.unlock() }
        var previous: DarwinBoolean = false
        guard SecKeychainGetUserInteractionAllowed(&previous) == errSecSuccess,
              SecKeychainSetUserInteractionAllowed(false) == errSecSuccess else { throw Self.unavailable }
        defer { _ = SecKeychainSetUserInteractionAllowed(previous.boolValue) }
        let authentication = LAContext()
        authentication.interactionNotAllowed = true
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: binding.account,
            kSecAttrSynchronizable as String: false,
            kSecUseAuthenticationContext as String: authentication
        ]
        if let keychain { query[kSecMatchSearchList as String] = [keychain] }
        return try body(keychain, query)
    }

    private func read(_ binding: Binding, query: [String: Any]) throws -> Item? {
        var query = query
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw Self.unavailable }
        guard let bytes = result as? Data, bytes.count <= 16_384,
              let item = try? JSONDecoder().decode(Item.self, from: bytes),
              item.binding == binding, Self.valid(item.secret) else {
            throw Self.invalidBinding
        }
        return item
    }
}
