import Foundation
import Security

/// Stores user passwords in the login keychain, one item per user.
enum Keychain {
    private static let service = "systems.hug.magicmount"

    private static func query(for id: UUID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: id.uuidString]
    }

    static func password(for id: UUID) -> String? {
        var query = query(for: id)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func hasPassword(for id: UUID) -> Bool {
        SecItemCopyMatching(query(for: id) as CFDictionary, nil) == errSecSuccess
    }

    /// Replaces the password in place, so the old one stays when saving fails.
    @discardableResult
    static func setPassword(_ password: String, for id: UUID, label: String) -> Bool {
        let values: [String: Any] = [kSecValueData as String: Data(password.utf8),
                                     kSecAttrLabel as String: label]
        let status = SecItemUpdate(query(for: id) as CFDictionary, values as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        let item = query(for: id).merging(values) { $1 }
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    static func deletePassword(for id: UUID) {
        SecItemDelete(query(for: id) as CFDictionary)
    }

    /// "Magic Mount: name", as Keychain Access shows it.
    static func label(user: String) -> String {
        "Magic Mount: \(user)"
    }

}
