import Foundation
import Security

/// The pasted OpenAI key in the login Keychain, so it outlives a restart. Readable only while the Mac is unlocked and
/// never synced to other devices. Only Forget Key removes it. Never logged.
enum KeyStore: CredentialStore { static let account = "OpenAI API key" }
/// The same for a pasted Anthropic key.
enum ClaudeKeyStore: CredentialStore { static let account = "Anthropic API key" }
/// An OpenAI key for questions about sound only, so it can never pay for a task.
enum HearingKeyStore: CredentialStore { static let account = "OpenAI API key for sound" }
enum PlanStore: CredentialStore { static let account = "ChatGPT subscription" }

protocol CredentialStore { static var account: String { get } }

extension CredentialStore {
    private static var service: String { "io.github.snikkam06.openvoicecursor" }


    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    static func load() -> String? {
        var item: CFTypeRef?
        var search = query
        search[kSecReturnData as String] = true
        search[kSecMatchLimit as String] = kSecMatchLimitOne
        guard SecItemCopyMatching(search as CFDictionary, &item) == errSecSuccess, let data = item as? Data,
              let key = String(data: data, encoding: .utf8), !key.isEmpty else { return nil }
        return key
    }

    /// Replaces any saved key. False when the Keychain refused it.
    @discardableResult
    static func save(_ key: String) -> Bool {
        let data = Data(key.utf8)
        let update = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if update == errSecSuccess { return true }
        guard update == errSecItemNotFound else { return false }
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        item[kSecAttrLabel as String] = "Glance " + account
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    static func delete() {
        SecItemDelete(query as CFDictionary)
    }
}
