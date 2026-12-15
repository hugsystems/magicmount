import Foundation
import NetFS

/// Thin wrapper around NetFS, the framework the Finder uses to connect to servers.
enum Mounter {
    struct Result: Sendable {
        let code: Int32
        let mountPoint: URL?

        // EEXIST can return another account's mount point.
        var succeeded: Bool { code == 0 }
    }

    /// Mounts below /Volumes. Without credentials, macOS signs in on its own, for example with
    /// a password saved in its keychain; with `allowsUI` it shows its own login window when that
    /// doesn't work. `guest` signs in as guest.
    /// Blocks until done, so call it off the main thread.
    static func mount(_ url: URL, credential: Credential?, password: String?, guest: Bool = false,
                      allowsUI: Bool) -> Result {
        let openOptions = NSMutableDictionary()
        openOptions["UIOption"] = allowsUI ? "AllowUI" : "NoUI"
        // kNetFSForceNewSessionKey: never inherit another account's SMB session.
        if credential != nil || guest { openOptions["ForceNewSession"] = true }
        if guest {
            // kNetFSUseGuestKey; Swift doesn't import the CFSTR macro.
            openOptions["Guest"] = true
        }
        var user: String?
        var secret: String?
        if let credential, credential.isActiveDirectory {
            guard let ticket = Kerberos.ticket(for: credential, in: Kerberos.tickets()) else {
                return Result(code: EAUTH, mountPoint: nil)
            }
            user = Kerberos.smbUser(ticket.principal)
        } else if let credential {
            user = credential.trimmedUser
            secret = password
        }
        var mountPoints: Unmanaged<CFArray>?
        let code = NetFSMountURLSync(url as CFURL, nil, user as CFString?, secret as CFString?,
                                     openOptions as CFMutableDictionary, nil, &mountPoints)
        let path = (mountPoints?.takeRetainedValue() as? [String])?.first
        return Result(code: code, mountPoint: code == 0 ? path.map { URL(fileURLWithPath: $0, isDirectory: true) } : nil)
    }

    /// What a NetFS error means. Some servers, Samba among them, answer "no such share"
    /// for a share they just listed; `listed` says the server listed it, so that means
    /// no access too.
    static func error(for code: Int32, listed: Bool = false) -> ConnectError {
        switch code {
        // Account locked, password expired or against policy: retrying only makes it worse.
        case EAUTH, EPERM, -5045, -5046, -5999: .signIn
        case ETIMEDOUT, EHOSTUNREACH, ENETUNREACH, EHOSTDOWN, ECONNREFUSED, -6602: .unreachable
        case EACCES: .noAccess
        case ENOENT, ENOTDIR, -6003: listed ? .noAccess : .noSuchShare
        case EEXIST: .mountedElsewhere
        case ECANCELED, Int32(userCanceledErr): .cancelled
        default: .mountFailed(code)
        }
    }
}

/// A busy volume stays mounted.
enum SafeUnmount {
    static func run(_ mountPoint: URL, using operation: (String, Int32) -> Int32 = { unmount($0, $1) }) -> Int32 {
        operation(mountPoint.path, 0) == 0 ? 0 : errno
    }
}

/// The SMB volumes macOS has mounted. Reads the kernel's mount table with MNT_NOWAIT,
/// so a server that went away with the network can't hang the app.
enum Volumes {
    struct Mount: Equatable, Sendable {
        let host: String
        let share: String
        let port: Int?
        let user: String?
        let mountPoint: URL
        var filesystemID: UInt64? = nil

        var path: String { share.lowercased() }

        func sameTarget(_ url: URL) -> Bool {
            guard url.scheme?.lowercased() == "smb",
                  let target = url.host(percentEncoded: false) else { return false }
            let hostname = target.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            return host.lowercased() == hostname.lowercased()
                && (port ?? 445) == (url.port ?? 445)
                && path == Volumes.sharePath(url.path(percentEncoded: true).dropFirst())?.lowercased()
        }
    }

    static func smbMounts() -> [Mount] {
        let count = Int(getfsstat(nil, 0, MNT_NOWAIT))
        guard count > 0 else { return [] }
        let capacity = count + 8
        let buffer = UnsafeMutablePointer<statfs>.allocate(capacity: capacity)
        defer { buffer.deallocate() }
        let found = Int(getfsstat(buffer, Int32(capacity * MemoryLayout<statfs>.stride), MNT_NOWAIT))
        var mounts: [Mount] = []
        for index in 0..<max(found, 0) {
            var info = buffer[index]
            guard string(&info.f_fstypename) == "smbfs",
                  var mount = parse(from: string(&info.f_mntfromname), on: string(&info.f_mntonname)) else { continue }
            mount.filesystemID = withUnsafeBytes(of: info.f_fsid) { $0.loadUnaligned(as: UInt64.self) }
            mounts.append(mount)
        }
        return mounts
    }

    /// `//user@host/share/folder` as the mount table shows it.
    static func parse(from source: String, on mountPoint: String) -> Mount? {
        guard source.hasPrefix("//") else { return nil }
        let rest = source.dropFirst(2)
        guard let slash = rest.firstIndex(of: "/") else { return nil }
        var authority = rest[..<slash]
        var user: String?
        if let at = authority.lastIndex(of: "@") {
            // Split before decoding. Finder writes an empty password for guest mounts.
            let name = authority[..<at].prefix { $0 != ":" }
            if !name.isEmpty {
                guard let decoded = name.removingPercentEncoding,
                      decoded.rangeOfCharacter(from: .controlCharacters) == nil,
                      !decoded.contains(":") else { return nil }
                user = decoded
            }
            authority = authority[authority.index(after: at)...]
        }
        let decoded = authority.removingPercentEncoding ?? String(authority)
        guard !decoded.contains(where: { "/\\@".contains($0) || $0.isWhitespace }),
              let address = ServerAddress(decoded),
              let share = sharePath(rest[rest.index(after: slash)...]) else { return nil }
        return Mount(host: address.host.lowercased(), share: share, port: address.port, user: user,
                     mountPoint: URL(fileURLWithPath: mountPoint, isDirectory: true))
    }

    private static func sharePath(_ encoded: Substring) -> String? {
        let path = encoded.last == "/" ? encoded.dropLast() : encoded
        guard !path.lowercased().contains("%2f"), let decoded = path.removingPercentEncoding,
              decoded.rangeOfCharacter(from: .controlCharacters) == nil,
              !decoded.contains("\\"),
              decoded.split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
        return decoded
    }

    /// Location only. This lookup cannot establish ownership.
    static func mountPoint(for url: URL, in mounts: [Mount]? = nil) -> URL? {
        (mounts ?? smbMounts()).first { $0.sameTarget(url) }?.mountPoint
    }

    private static func string<T>(_ field: inout T) -> String {
        withUnsafeBytes(of: &field) { bytes in
            String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}

extension Volumes.Mount {
    init(host: String, path: String, mountPoint: URL) {
        self.init(host: host, share: path, port: nil, user: nil, mountPoint: mountPoint)
    }
}
