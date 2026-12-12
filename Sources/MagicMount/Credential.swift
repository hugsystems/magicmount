import Foundation

/// A user account for servers. The password lives in the keychain, never here.
struct Credential: Codable, Identifiable, Hashable {
    var id = UUID()
    /// `name`, `DOMAIN\\name` or `name@example.com`.
    var user = ""

    var trimmedUser: String {
        user.trimmingCharacters(in: .whitespaces)
    }

    /// Whether the editor may save it.
    func isComplete(password: String, hasSavedPassword: Bool) -> Bool {
        !trimmedUser.isEmpty && (hasSavedPassword || !password.isEmpty)
    }

    /// smbutil wants `DOMAIN;name`.
    var smbutilUser: String {
        let user = trimmedUser
        if let slash = user.firstIndex(of: "\\") {
            return String(user[..<slash]) + ";" + String(user[user.index(after: slash)...])
        }
        if let at = user.lastIndex(of: "@") {
            return String(user[user.index(after: at)...]) + ";" + String(user[..<at])
        }
        return user
    }
}

extension Credential {
    enum CodingKeys: String, CodingKey {
        case id, user
    }

    /// Missing fields get their defaults; unknown ones are ignored.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        user = try container.decodeIfPresent(String.self, forKey: .user) ?? ""
    }
}
