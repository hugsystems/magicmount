import Foundation
import GSS

/// A Kerberos ticket in the user's credential caches, as `klist -A` lists them.
struct KerberosTicket: Equatable, Sendable {
    let principal: String
    let expires: Date

    func renewalDate(now: Date) -> Date {
        expires.addingTimeInterval(-min(1800, max(0, expires.timeIntervalSince(now) / 2)))
    }
}

enum Kerberos {
    /// All valid tickets. Reads only names and lifetimes, never the keys.
    static func tickets() -> [KerberosTicket] {
        var tickets: [KerberosTicket] = []
        var iterationStatus: OM_uint32 = 0
        _ = gss_iter_creds(&iterationStatus, 0, &__gss_krb5_mechanism_oid_desc) { _, credential in
            guard let credential, let copied = GSSCredentialCopyName(credential) else { return }
            // Its own status variable: the outer one is still in use by gss_iter_creds,
            // and touching it here made Swift stop the app (exclusive access).
            var releaseStatus: OM_uint32 = 0
            var name: gss_name_t? = copied
            defer { gss_release_name(&releaseStatus, &name) }
            let lifetime = GSSCredentialGetLifetime(credential)
            guard lifetime > 0,
                  let principal = GSSNameCreateDisplayString(copied)?.takeRetainedValue() as String?
            else { return }
            guard principal.contains("@") else { return }
            let seconds = lifetime == GSS_C_INDEFINITE ? 365 * 86400 : TimeInterval(lifetime)
            tickets.append(KerberosTicket(principal: principal, expires: Date(timeIntervalSinceNow: seconds)))
        }
        return tickets
    }

    /// `DOMAIN;name`, the way the SMB client names a Kerberos user.
    static func smbUser(_ principal: String) -> String {
        guard let at = principal.lastIndex(of: "@") else { return principal }
        return principal[principal.index(after: at)...].uppercased() + ";" + principal[..<at]
    }

    /// The newest ticket of a user.
    static func ticket(for credential: Credential, in tickets: [KerberosTicket]) -> KerberosTicket? {
        tickets.filter { credential.matches(ticketPrincipal: $0.principal) }.max { $0.expires < $1.expires }
    }

    struct Failure: Error, Equatable {
        let message: String
        /// The domain controller rejected the password. Trying again could lock the account.
        let rejectsPassword: Bool
        /// No domain controller answered, usually outside the office network.
        let unreachable: Bool
    }

    /// One kinit at a time, so a background job and a click don't both sign in.
    private static let lock = NSLock()

    static func cachePrincipal(_ data: Data, expected: String) -> String? {
        struct Header: Decodable { let cache: String; let principal: String }
        guard let header = try? JSONDecoder().decode(Header.self, from: data),
              header.cache.lowercased() == expected.lowercased(),
              Credential(kind: .kerberos, user: header.principal).isComplete(password: "", hasSavedPassword: true)
        else { return nil }
        return header.principal
    }

    // Read the result of this kinit, not the default cache or a before/after diff.
    static func signIn(_ credential: Credential, password: String, cancelled: Locked<Bool>) -> Result<String, Failure> {
        guard credential.isActiveDirectory, credential.isComplete(password: password, hasSavedPassword: false),
              !password.contains(where: { $0.isNewline }), password.utf8.count < 4096 else {
            return .failure(failure(from: "invalid input"))
        }
        return lock.withLock {
            guard !cancelled.value else { return .failure(failure(from: "cancelled")) }
            let cache = "API:" + credential.id.uuidString
            var args = ["--no-change-default", "--canonicalize", "--enterprise", "--cache=" + cache]
            args += credential.kdcArguments
            if let error = kinit(args + [credential.enterprisePrincipal], password: password, cancelled: cancelled) {
                return .failure(error)
            }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/klist")
            process.arguments = ["--json", "-c", cache]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            do { try process.run() } catch { return .failure(failure(from: "missing ticket")) }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0, let name = cachePrincipal(data, expected: cache) else {
                return .failure(failure(from: "missing ticket"))
            }
            return .success(name)
        }
    }

    /// Runs `kinit`, so the ticket lands in the user's credential cache like any other.
    /// The password goes through a pipe, never into the arguments.
    private static func kinit(_ arguments: [String], password: String, cancelled: Locked<Bool>) -> Failure? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/kinit")
        process.arguments = ["--password-file=STDIN"] + arguments
        var environment = ProcessInfo.processInfo.environment
        environment["LC_ALL"] = "C"
        process.environment = environment
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = output
        do {
            try process.run()
        } catch {
            return Failure(message: error.localizedDescription, rejectsPassword: false, unreachable: false)
        }
        try? input.fileHandleForWriting.write(contentsOf: Data((password + "\n").utf8))
        try? input.fileHandleForWriting.close()
        let data = Locked(Data())
        let drained = DispatchGroup()
        drained.enter()
        DispatchQueue.global(qos: .utility).async {
            defer { drained.leave() }
            data.value = output.fileHandleForReading.readDataToEndOfFile()
        }
        let deadline = Date().addingTimeInterval(20)
        while process.isRunning, !cancelled.value, Date() < deadline { usleep(50_000) }
        let timedOut = process.isRunning
        if timedOut { process.terminate() }
        if timedOut {
            for _ in 0..<20 where process.isRunning { usleep(50_000) }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
        process.waitUntilExit()
        drained.wait()
        guard process.terminationStatus != 0 || timedOut else { return nil }

        let text = String(decoding: data.value, as: UTF8.self)
        let detail = (text.split(whereSeparator: \.isNewline).last.map(String.init) ?? "")
            .replacingOccurrences(of: "kinit: ", with: "")
            .replacingOccurrences(of: "krb5_get_init_creds: ", with: "")

        return timedOut ? failure(from: "timed out")
                        : failure(from: detail)
    }

    /// Turns kinit's message into something a person can act on.
    static func failure(from detail: String) -> Failure {
        let lower = detail.lowercased()
        let unreachable = ["unable to reach any kdc", "cannot contact any kdc", "cannot resolve",
                           "no route", "network is unreachable"].contains { lower.contains($0) }
        let rejected = ["password incorrect", "preauthentication failed", "pre-authentication failed", "revoked", "locked", "expired"]
            .contains { lower.contains($0) }
        return Failure(message: explain(lower), rejectsPassword: rejected, unreachable: unreachable && !rejected)
    }

    private static func explain(_ lower: String) -> String {
        func has(_ words: String...) -> Bool { words.contains { lower.contains($0) } }
        if has("missing ticket") {
            return String(localized: "The Kerberos ticket could not be matched to this sign-in.")
        }
        if has("timed out", "timeout") {
            return String(localized: "Sign-in timed out. Check your connection and request a ticket again.")
        }
        if has("invalid input") {
            return String(localized: "Check the saved user name and password in Users.")
        }
        if has("unable to reach any kdc", "cannot contact any kdc", "cannot resolve", "timed out", "no route", "network is unreachable") {
            return String(localized: "No domain controller reachable. Are you in the office network or VPN?")
        }
        if has("password incorrect", "preauthentication failed", "pre-authentication failed") {
            return String(localized: "The password is wrong.")
        }
        if has("revoked", "locked") {
            return String(localized: "The account is locked.")
        }
        if has("expired") {
            return String(localized: "The password has expired. Change it first, for example on a Windows PC.")
        }
        if has("client not found", "not found in kerberos database", "client_not_found") {
            return String(localized: "The domain doesn't know this user.")
        }
        if has("wrong realm") {
            return String(localized: "The domain doesn't match. Try the name with the full domain, like name@ad.example.com.")
        }
        return String(localized: "Could not get a Kerberos ticket. Check the user name and domain controller.")
    }
}
