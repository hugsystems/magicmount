import AppKit
import Darwin

/// The command line talks to the running app over a Unix socket in Application Support,
/// readable only by the user. One request per connection: the client sends JSON, then
/// the app answers with JSON and closes. Passwords travel in the request, never in argv.
enum CLI {
    struct Request: Codable {
        var arguments: [String]
        var password: String?
        /// Where the command was typed; relative paths start there, not at the app's `/`.
        var directory: String?
    }

    /// Exit codes: 0 done, 1 failed, 2 typed wrong, 3 the app can't be reached.
    enum Exit {
        static let ok: Int32 = 0
        static let failed: Int32 = 1
        static let usage: Int32 = 2
        static let unreachable: Int32 = 3
    }

    /// Leave time to send a timeout response before the client's socket expires.
    static let handlerTimeout: TimeInterval = 110
    static let timeout: TimeInterval = 120

    struct Response: Codable {
        var output: String
        var status: Int32
    }

    static var socketURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/Magic Mount/cli.sock")
    }

    /// Whether these arguments are a command rather than an app launch. Everything but the
    /// flags macOS adds is: a typo must fail, not start a second app that connects shares.
    static func isCommand(_ arguments: [String]) -> Bool {
        guard let first = arguments.first else { return false }
        if Command.words.contains(first.lowercased()) { return true }
        let launchFlags = ["-psn_", "-NS", "-Apple"]
        return !launchFlags.contains { first.hasPrefix($0) }
    }

    // MARK: Client

    static func runClient(_ arguments: [String]) -> Never {
        let command: Command
        do {
            command = try Command.parse(arguments)
        } catch {
            fail("\(error)", status: Exit.usage)
        }
        switch command {
        case .help:
            print(Command.usage)
            exit(0)
        case .version:
            let info = appBundle.infoDictionary ?? [:]
            print("Magic Mount \(info["CFBundleShortVersionString"] as? String ?? "?") (\(info["CFBundleVersion"] as? String ?? "?"))")
            exit(0)
        default:
            break
        }

        // As root the socket would be looked for in /var/root, and the shares belong to the user.
        if getuid() == 0 {
            fail("Run magicmount as yourself, not as root or with sudo.", status: Exit.usage)
        }

        var password: String?
        if command.needsPassword {
            password = readPassword()
            if password?.isEmpty ?? true { fail("A password is required.") }
        }

        var fd = UnixSocket.connect(socketURL.path)
        if fd == nil {
            if case .quit = command {
                print("Magic Mount isn't running.")
                exit(0)
            }
            openApp()
            let deadline = Date().addingTimeInterval(15)
            while fd == nil, Date() < deadline {
                usleep(200_000)
                fd = UnixSocket.connect(socketURL.path)
            }
        }
        guard let fd else { fail("Magic Mount doesn't answer. Open the app and try again.", status: Exit.unreachable) }

        var wait = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
        let request = Request(arguments: arguments, password: password,
                              directory: FileManager.default.currentDirectoryPath)
        guard let data = try? JSONEncoder().encode(request), UnixSocket.write(fd, data) else {
            fail("Couldn't talk to Magic Mount.", status: Exit.unreachable)
        }
        shutdown(fd, SHUT_WR)
        let answer = UnixSocket.readAll(fd)
        close(fd)
        guard let response = try? JSONDecoder().decode(Response.self, from: answer) else {
            fail("Magic Mount didn't answer within \(Int(timeout)) seconds.", status: Exit.unreachable)
        }
        if !response.output.isEmpty {
            let text = response.output.hasSuffix("\n") ? response.output : response.output + "\n"
            try? FileHandle(fileDescriptor: response.status == 0 ? 1 : 2).write(contentsOf: Data(text.utf8))
        }
        exit(response.status)
    }

    private static func fail(_ message: String, status: Int32 = Exit.failed) -> Never {
        FileHandle.standardError.write(Data("magicmount: \(message)\n".utf8))
        exit(status)
    }

    /// A path from the command line, relative to where it was typed.
    static func resolve(_ path: String, in directory: String?) -> URL {
        let expanded = (path as NSString).expandingTildeInPath
        guard !expanded.hasPrefix("/"), let directory else { return URL(fileURLWithPath: expanded) }
        return URL(fileURLWithPath: expanded, relativeTo: URL(fileURLWithPath: directory, isDirectory: true))
            .standardizedFileURL
    }

    /// From the terminal without echo, or one line from a pipe.
    private static func readPassword() -> String? {
        if isatty(0) != 0 {
            var buffer = [CChar](repeating: 0, count: 1024)
            guard readpassphrase("Password: ", &buffer, buffer.count, RPP_STDIN) != nil else { return nil }
            let password = String(cString: buffer)
            buffer.withUnsafeMutableBufferPointer { $0.update(repeating: 0) }
            return password
        }
        return readLine(strippingNewline: true)
    }

    /// The app bundle, also when the binary is called through a symlink such as Homebrew's `magicmount`.
    static var appBundle: Bundle {
        guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() else { return .main }
        let app = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        guard app.pathExtension == "app", let bundle = Bundle(url: app) else { return .main }
        return bundle
    }

    /// Starts the app through Launch Services, or reopens it if it runs already.
    /// Called through a symlink, Bundle.main may not be the app, so the app comes from
    /// the running copy, this binary's bundle, or Launch Services.
    static func openApp(at url: URL? = nil) {
        let bundle = appBundle
        let own = bundle.bundleIdentifier == SingleInstance.bundleIdentifier ? bundle.bundleURL : nil
        guard let app = url ?? SingleInstance.other()?.bundleURL ?? own
                ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: SingleInstance.bundleIdentifier) else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        let done = DispatchSemaphore(value: 0)
        NSWorkspace.shared.openApplication(at: app, configuration: configuration) { _, _ in
            done.signal()
        }
        _ = done.wait(timeout: .now() + 10)
    }
}

// MARK: Server

/// Accepts command line requests in the running app.
final class CLIServer: @unchecked Sendable {
    private let handler: @MainActor (CLI.Request) async -> CLI.Response
    private let lock = NSLock()
    private var listenerFD: Int32 = -1
    private var listener: Int32 {
        get { lock.withLock { listenerFD } }
        set { lock.withLock { listenerFD = newValue } }
    }

    init(handler: @escaping @MainActor (CLI.Request) async -> CLI.Response) {
        self.handler = handler
    }

    func start() {
        let url = CLI.socketURL
        let manager = FileManager.default
        let directory = url.deletingLastPathComponent()
        try? manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                     attributes: [.posixPermissions: 0o700])
        chmod(directory.path, 0o700)
        if let other = UnixSocket.connect(url.path) {
            close(other)
            Log.error("Another Magic Mount answers commands already")
            return
        }
        unlink(url.path)
        guard let fd = UnixSocket.listen(url.path) else {
            Log.error("Couldn't open the command socket")
            return
        }
        chmod(url.path, 0o600)
        listener = fd
        let thread = Thread { [self] in acceptLoop() }
        thread.name = "Magic Mount commands"
        thread.start()
    }

    func stop() {
        let fd = listener
        listener = -1
        if fd >= 0 { close(fd) }
        unlink(CLI.socketURL.path)
    }

    private func acceptLoop() {
        while true {
            let fd = listener
            guard fd >= 0 else { return }
            let client = accept(fd, nil, nil)
            if client < 0 {
                switch errno {
                case EINTR, ECONNABORTED: continue
                case EMFILE, ENFILE: usleep(100_000); continue
                default: return
                }
            }
            // Only this user may give commands; the socket's folder is private, but be sure.
            var uid = uid_t(), gid = gid_t()
            guard getpeereid(client, &uid, &gid) == 0, uid == getuid() else {
                close(client)
                continue
            }
            // A client that gave up must not take the app down with SIGPIPE.
            UnixSocket.ignoreBrokenPipe(client)
            var wait = timeval(tv_sec: 10, tv_usec: 0)
            setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
            DispatchQueue.global(qos: .userInitiated).async { [self] in serve(client) }
        }
    }

    private func serve(_ client: Int32) {
        let data = UnixSocket.readAll(client)
        guard let request = try? JSONDecoder().decode(CLI.Request.self, from: data) else {
            close(client)
            return
        }
        let handler = handler
        let done = DispatchSemaphore(value: 0)
        let box = Locked(CLI.Response(output: "", status: CLI.Exit.failed))
        let task = Task { @MainActor in
            guard !Task.isCancelled else { return }
            box.value = await handler(request)
            done.signal()
        }
        let response: CLI.Response
        if done.wait(timeout: .now() + CLI.handlerTimeout) == .success {
            response = box.value
        } else {
            task.cancel()
            response = CLI.Response(output: "magicmount: Timed out waiting for the command.", status: CLI.Exit.failed)
        }
        if let answer = try? JSONEncoder().encode(response) {
            _ = UnixSocket.write(client, answer)
        }
        close(client)
    }
}

// MARK: Sockets

enum UnixSocket {
    private static func withAddress<T>(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T? {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard bytes.count < capacity else { return nil }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                body($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }

    static func connect(_ path: String) -> Int32? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        let result = withAddress(path) { Darwin.connect(fd, $0, $1) } ?? -1
        guard result == 0 else {
            close(fd)
            return nil
        }
        ignoreBrokenPipe(fd)
        return fd
    }

    /// Writing to a socket whose other end is gone fails with EPIPE instead of killing the process.
    static func ignoreBrokenPipe(_ fd: Int32) {
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    static func listen(_ path: String) -> Int32? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        let bound = withAddress(path) { bind(fd, $0, $1) } ?? -1
        guard bound == 0, Darwin.listen(fd, 8) == 0 else {
            close(fd)
            return nil
        }
        return fd
    }

    static func readAll(_ fd: Int32) -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = read(fd, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { break }
            data.append(buffer, count: count)
            if data.count > 4_000_000 { break }
        }
        return data
    }

    static func write(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let count = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { return false }
                offset += count
            }
            return true
        }
    }
}
