import Foundation

/// Lists the shares on a server with `smbutil view`. macOS has no public API for this.
enum Discovery {
    /// Blocks for up to 20 seconds, so call it off the main thread.
    static func shares(on address: ServerAddress, credential: Credential?, password: String?,
                       guest: Bool = false) -> Result<[String], ConnectError> {
        var flags = ["-N"]
        var user: String?
        var typed: String?
        if guest {
            // -g: guest only, no other way to sign in.
            flags = ["-N", "-g"]
        } else if let credential, credential.isActiveDirectory {
            guard let ticket = Kerberos.ticket(for: credential, in: Kerberos.tickets()) else { return .failure(.signIn) }
            user = Kerberos.smbUser(ticket.principal)
        } else if let credential {
            // -f: sign in on its own, don't reuse a session of another user.
            flags = ["-f"]
            user = credential.smbutilUser
            typed = password ?? ""
        }
        if guest || credential?.isActiveDirectory == true { flags.append("-f") }
        let target = target(on: address, user: user)
        let (status, output) = run(["/usr/bin/smbutil", "view"] + flags + [target], password: typed)
        if status == 0 {
            let names = parse(output)
            Log.info("Server lists \(names.count) shares")
            return .success(names)
        }
        var last = output.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
        // Never log the password, should smbutil ever echo it.
        if let typed, !typed.isEmpty { last = last.replacingOccurrences(of: typed, with: "•••") }
        Log.error("smbutil view ended with \(status)")
        if status == 77 || output.localizedCaseInsensitiveContains("authentication") {
            return .failure(guest ? .guestRejected : .signIn)
        }
        if status == 68 || output.localizedCaseInsensitiveContains("connection failed") {
            return .failure(.unreachable)
        }
        return .failure(.other(last.isEmpty ? String(localized: "The shares couldn't be listed.") : last))
    }

    // A server can accept the login but refuse share enumeration (e.g. broken RPC).
    static func authorize(on address: ServerAddress, credential: Credential, password: String) -> Bool {
        guard !credential.isActiveDirectory, !password.isEmpty else { return false }
        let destination = target(on: address, user: credential.smbutilUser)
        return run(["/usr/bin/smbutil", "view", "-f", "-A", destination], password: password).0 == 0
    }

    static func target(on address: ServerAddress, user: String?) -> String {
        // Keep the SMB domain separator, escape URL delimiters in the account name.
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~;"))
        let login = user?.addingPercentEncoding(withAllowedCharacters: allowed)
        let port = address.port.map { ":\($0)" } ?? ""
        return "//" + (login.map { $0 + "@" } ?? "") + address.urlHost + port
    }

    /// Disk shares from `smbutil view` output. Hidden ones like `C$` stay out.
    /// Columns are padded with several spaces, so a name like "Backup Disk" stays whole.
    static func parse(_ output: String) -> [String] {
        let padded = #/^(.+?)\s{2,}(Disk|Pipe|Printer|Device)(\s|$)/#
        let tight = #/^(.+?)\s+(Disk|Pipe|Printer|Device)(\s|$)/#
        return output.split(whereSeparator: \.isNewline).compactMap { line in
            guard let match = line.firstMatch(of: padded) ?? line.firstMatch(of: tight),
                  match.2 == "Disk" else { return nil }
            let name = match.1.trimmingCharacters(in: .whitespaces)
            return name.hasSuffix("$") ? nil : name
        }
    }

    /// smbutil reads the password from a terminal only, so it runs under `script`,
    /// which gives it one. The password goes through a pipe, never into the arguments.
    private static func run(_ command: [String], password: String?) -> (Int32, String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/script")
        process.arguments = ["-q", "/dev/null"] + command
        var environment = ProcessInfo.processInfo.environment
        environment["LANG"] = "C"
        process.environment = environment
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = output
        let buffer = Locked(Data())
        output.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            buffer.modify { $0.append(chunk) }
        }
        var text: String { String(decoding: buffer.value, as: UTF8.self) }
        do {
            try process.run()
        } catch {
            return (-1, error.localizedDescription)
        }

        var sent = password == nil
        let deadline = Date().addingTimeInterval(20)
        while process.isRunning, Date() < deadline {
            if !sent, text.localizedCaseInsensitiveContains("password") {
                sent = true
                try? input.fileHandleForWriting.write(contentsOf: Data(((password ?? "") + "\n").utf8))
                buffer.value = Data()
            }
            usleep(50_000)
        }
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
        output.fileHandleForReading.readabilityHandler = nil
        let rest = output.fileHandleForReading.readDataToEndOfFile()
        buffer.modify { $0.append(rest) }
        try? input.fileHandleForWriting.close()
        return (process.terminationStatus, text)
    }
}
