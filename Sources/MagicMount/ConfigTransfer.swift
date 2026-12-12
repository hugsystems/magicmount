import Foundation

/// Export and import of `.magicmount` files, for the app and the command line.
@MainActor
enum ConfigTransfer {
    static func export(_ parts: ConfigParts, store: ShareStore, settings: AppSettings) -> ConfigFile {
        ConfigFile(servers: parts.contains(.servers) ? store.exportServers(withUsers: parts.contains(.users)) : nil,
                   settings: parts.contains(.settings) ? settings.fileSettings(startsAtLogin: LoginItem.isEnabled) : nil)
    }

    /// Takes over the chosen parts that the file has. Nothing is ever removed.
    static func importFile(_ file: ConfigFile, parts: ConfigParts, store: ShareStore, settings: AppSettings) -> ImportResult {
        var result = ImportResult()
        if parts.contains(.servers), let servers = file.servers {
            result = store.importServers(servers)
        }
        if parts.contains(.settings), let values = file.settings {
            result.settingsApplied = true
            result.languageChanged = settings.apply(values)
            if let isOn = values.startAtLogin, isOn != LoginItem.isEnabled {
                do {
                    try LoginItem.set(isOn)
                } catch {
                    result.loginItemError = error.localizedDescription
                }
            }
            Log.info("Imported settings")
        }
        return result
    }

    /// What a file holds, for messages: "3 servers and settings".
    static func describe(_ file: ConfigFile) -> String {
        var parts: [String] = []
        if let servers = file.servers { parts.append("\(servers.count) servers") }
        if file.settings != nil { parts.append("settings") }
        return parts.isEmpty ? "nothing" : parts.joined(separator: " and ")
    }
}
