import Foundation

/// Why a server or share couldn't be used. `code` stays the same in every language,
/// for scripts reading `magicmount status --json`.
enum ConnectError: Error, Equatable, Sendable {
    case signIn
    case guestRejected
    case unreachable
    case unknownHost
    case noSuchShare
    /// The server knows the share, but this account may not open it.
    case noAccess
    /// Already mounted under another address or user, so it isn't ours.
    case mountedElsewhere
    /// The user closed the macOS login window.
    case cancelled
    case mountFailed(Int32)
    /// Text from smbutil or the system.
    case other(String)

    var code: String {
        switch self {
        case .signIn: "signIn"
        case .guestRejected: "guestRejected"
        case .unreachable: "unreachable"
        case .unknownHost: "unknownHost"
        case .noSuchShare: "noSuchShare"
        case .noAccess: "noAccess"
        case .mountedElsewhere: "mountedElsewhere"
        case .cancelled: "cancelled"
        case .mountFailed: "mountFailed"
        case .other: "other"
        }
    }

    var message: String {
        switch self {
        case .signIn: String(localized: "The server rejected the sign-in.")
        case .guestRejected: String(localized: "The server doesn't allow guests.")
        case .unreachable: String(localized: "The server can't be reached.")
        case .unknownHost: String(localized: "The server name can't be found on this network.")
        case .noSuchShare: String(localized: "The share doesn't exist on this server.")
        case .noAccess: String(localized: "You don't have access to this share.")
        case .mountedElsewhere: String(localized: "Already connected through another server or user.")
        case .cancelled: String(localized: "Cancelled")
        case .mountFailed(let code): String(localized: "The share couldn't be connected (error \(Int(code))).")
        case .other(let text): text
        }
    }
}
