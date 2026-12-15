import AppKit

extension ShareStore {
    /// Version, servers and shares with their state, and the end of the log.
    /// No passwords: they are never in the store or the log.
    func diagnostics(logLines: Int = 80) -> String {
        let info = Bundle.main.infoDictionary ?? [:]
        let os = ProcessInfo.processInfo.operatingSystemVersion
        var lines = [
            "Magic Mount \(info["CFBundleShortVersionString"] as? String ?? "?") (\(info["CFBundleVersion"] as? String ?? "?"))",
            "macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
            "Date: \(Date.now.formatted(.iso8601))",
            "",
        ]
        for server in servers {
            let signIn = credential(for: server).map { $0.isActiveDirectory ? "Active Directory" : "user" } ?? (server.signsInAsGuest ? "guest" : "macOS")
            var flags: [String] = []
            if server.usesAllShares { flags.append("all shares") }
            if server.connectsAllAutomatically { flags.append("all automatic") }
            if unreachable.contains(server.id) { flags.append("unreachable") }
            lines.append("Server \(server.title) (\(signIn); \(flags.joined(separator: ", ")))")
            if let error = serverErrors[server.id] { lines.append("  Error: \(error.message)") }
            for share in shares(of: server) {
                let auto = server.connectsAutomatically(share.name) ? "auto" : "manual"
                lines.append("  \(share.name) [\(auto)]: \(Self.describe(state(of: share)))")
            }
        }
        if servers.isEmpty { lines.append("No servers") }
        lines.append("")
        lines.append("Log (last \(logLines) lines):")
        lines.append(contentsOf: Log.lastLines(logLines))
        return lines.joined(separator: "\n")
    }

    nonisolated static func describe(_ state: ShareState) -> String {
        switch state {
        case .disconnected: "disconnected"
        case .connecting: "connecting"
        case .connected(let url): "connected at \(url.path)"
        case .failed(let error): "failed: \(error.message)"
        case .noAccess: "no access"
        }
    }
}
