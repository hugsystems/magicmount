import AppKit
import os

/// Writes to the system log and to ~/Library/Logs/Magic Mount/Magic Mount.log, so failed
/// connections can be read later. Never pass passwords.
enum Log {
    static let fileURL = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: "Library/Logs/Magic Mount/Magic Mount.log")
    private static let logger = Logger(subsystem: "systems.hug.magicmount", category: "app")
    private static let queue = DispatchQueue(label: "systems.hug.magicmount.log")
    private static let maxSize = 2_000_000
    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter
    }()

    static func info(_ message: String) {
        logger.info("\(message, privacy: .private)")
        write("INFO ", message)
    }

    static func error(_ message: String) {
        logger.error("\(message, privacy: .private)")
        write("ERROR", message)
    }

    /// The newest lines of the log file, for "Copy Diagnostics".
    static func lastLines(_ count: Int) -> [String] {
        queue.sync {
            guard let data = try? Data(contentsOf: fileURL) else { return [] }
            let lines = String(decoding: data.suffix(400_000), as: UTF8.self).split(whereSeparator: \.isNewline)
            return lines.suffix(count).map(String.init)
        }
    }

    /// Opens the log in Console.
    @MainActor static func show() {
        queue.sync {
            if !FileManager.default.fileExists(atPath: fileURL.path) { append("") }
        }
        NSWorkspace.shared.open(fileURL)
    }

    private static func write(_ level: String, _ message: String) {
        let date = Date()
        queue.async { append("\(formatter.string(from: date)) \(level) \(message)\n") }
    }

    /// Keeps one old file, so the log never grows past about 4 MB.
    private static func append(_ line: String) {
        let manager = FileManager.default
        try? manager.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let size = (try? manager.attributesOfItem(atPath: fileURL.path))?[.size] as? Int, size > maxSize {
            let old = fileURL.deletingLastPathComponent().appending(path: "Magic Mount.old.log")
            try? manager.removeItem(at: old)
            try? manager.moveItem(at: fileURL, to: old)
        }
        if let handle = try? FileHandle(forWritingTo: fileURL) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
            try? handle.close()
        } else {
            try? Data(line.utf8).write(to: fileURL)
        }
    }
}
