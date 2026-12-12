import Foundation
import NetFS

/// Thin wrapper around NetFS, the framework the Finder uses to connect to servers.
enum Mounter {
    struct Result: Sendable {
        let code: Int32
        let mountPoint: URL?

        var succeeded: Bool { code == 0 || code == EEXIST }
    }

    /// Mounts below /Volumes. Without credentials, macOS signs in on its own, for example with
    /// a password saved in its keychain; with `allowsUI` it shows its own login window when that
    /// doesn't work. `guest` signs in as guest.
    /// Blocks until done, so call it off the main thread.
    static func mount(_ url: URL, credential: Credential?, password: String?, guest: Bool = false,
                      allowsUI: Bool) -> Result {
        let openOptions = NSMutableDictionary()
        openOptions["UIOption"] = allowsUI ? "AllowUI" : "NoUI"
        if guest {
            // kNetFSUseGuestKey; Swift doesn't import the CFSTR macro.
            openOptions["Guest"] = true
        }
        var user: String?
        var secret: String?
        if let credential {
            user = credential.trimmedUser
            secret = password
        }
        var mountPoints: Unmanaged<CFArray>?
        let code = NetFSMountURLSync(url as CFURL, nil, user as CFString?, secret as CFString?,
                                     openOptions as CFMutableDictionary, nil, &mountPoints)
        let path = (mountPoints?.takeRetainedValue() as? [String])?.first
        return Result(code: code, mountPoint: path.map { URL(fileURLWithPath: $0) })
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

/// Unmounts a share whose server is gone: first normally, so nothing that can still be
/// written gets lost, then forced. Blocks, so call it off the main thread.
enum ForcedUnmount {
    static func run(_ mountPoint: URL) -> Int32 {
        if unmount(mountPoint.path, 0) == 0 { return 0 }
        return unmount(mountPoint.path, MNT_FORCE) == 0 ? 0 : errno
    }
}

/// The SMB volumes macOS has mounted. Reads the kernel's mount table with MNT_NOWAIT,
/// so a server that went away with the network can't hang the app.
enum Volumes {
    struct Mount: Equatable {
        let host: String
        let path: String
        let mountPoint: URL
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
                  let mount = parse(from: string(&info.f_mntfromname), on: string(&info.f_mntonname)) else { continue }
            mounts.append(mount)
        }
        return mounts
    }

    /// `//user@host/share/folder` as the mount table shows it.
    static func parse(from source: String, on mountPoint: String) -> Mount? {
        guard source.hasPrefix("//") else { return nil }
        let rest = source.dropFirst(2)
        guard let slash = rest.firstIndex(of: "/") else { return nil }
        var authority = String(rest[..<slash])
        if let at = authority.lastIndex(of: "@") {
            authority = String(authority[authority.index(after: at)...])
        }
        let host: String
        if authority.hasPrefix("["), let close = authority.firstIndex(of: "]") {
            host = String(authority[authority.index(after: authority.startIndex)..<close])
        } else if authority.filter({ $0 == ":" }).count > 1 {
            host = authority
        } else {
            host = authority.split(separator: ":").first.map(String.init) ?? authority
        }
        let path = String(rest[rest.index(after: slash)...])
        return Mount(host: (host.removingPercentEncoding ?? host).lowercased(),
                     path: normalized(path.removingPercentEncoding ?? path),
                     mountPoint: URL(fileURLWithPath: mountPoint))
    }

    /// The local mount point if macOS has already mounted this share, whoever mounted it.
    static func mountPoint(for url: URL, in mounts: [Mount]? = nil) -> URL? {
        let host = url.host(percentEncoded: false).map {
            $0.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
        }
        let path = normalized(url.path(percentEncoded: false))
        return (mounts ?? smbMounts()).first { $0.host == host && $0.path == path }?.mountPoint
    }

    private static func normalized(_ path: String) -> String {
        path.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    private static func string<T>(_ field: inout T) -> String {
        withUnsafeBytes(of: &field) { bytes in
            String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}
