import Foundation
import Observation

/// App-wide settings, saved in the user defaults.
@MainActor
@Observable
final class AppSettings {
    static let shared = AppSettings()

    private enum Key {
        static let showsMenuBarIcon = "showsMenuBarIcon"
        static let disconnectsOnQuit = "disconnectsOnQuit"
        static let disconnectsWhenLost = "disconnectsWhenLost"
        static let hasOnboarded = "hasOnboarded"
        static let appleLanguages = "AppleLanguages"
        static let exportParts = "exportChoice"
        static let serverSort = "serverSort"
        static let userSort = "userSort"
    }

    /// The app's language: follow the system, or a fixed one. Takes effect after a restart.
    enum Language: String, CaseIterable, Identifiable {
        case system, de, en
        var id: Self { self }
    }

    @ObservationIgnored private let defaults: UserDefaults

    /// Off: the icon stays hidden, even when a share fails. Opening the app again shows Settings.
    var showsMenuBarIcon: Bool {
        didSet { defaults.set(showsMenuBarIcon, forKey: Key.showsMenuBarIcon) }
    }

    /// Unmount every share when Magic Mount quits. On by default.
    var disconnectsOnQuit: Bool {
        didSet { defaults.set(disconnectsOnQuit, forKey: Key.disconnectsOnQuit) }
    }

    /// Unmount a server's shares when it stops answering, so the Finder doesn't ask. On by default.
    var disconnectsWhenLost: Bool {
        didSet { defaults.set(disconnectsWhenLost, forKey: Key.disconnectsWhenLost) }
    }

    var language: Language {
        didSet {
            if language == .system {
                defaults.removeObject(forKey: Key.appleLanguages)
            } else {
                defaults.set([language.rawValue], forKey: Key.appleLanguages)
            }
        }
    }

    var hasOnboarded: Bool {
        didSet { defaults.set(hasOnboarded, forKey: Key.hasOnboarded) }
    }

    /// What the last export included.
    var exportParts: ConfigParts {
        didSet { defaults.set(exportParts.rawValue, forKey: Key.exportParts) }
    }

    /// How the tables in Settings are sorted. Nil: in the order added.
    var serverSort: ListSort? {
        didSet { defaults.set(serverSort?.text, forKey: Key.serverSort) }
    }

    var userSort: ListSort? {
        didSet { defaults.set(userSort?.text, forKey: Key.userSort) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        showsMenuBarIcon = defaults.object(forKey: Key.showsMenuBarIcon) as? Bool ?? true
        disconnectsOnQuit = defaults.object(forKey: Key.disconnectsOnQuit) as? Bool ?? true
        // Off by default: forcing a lost share off can cost unsaved work on a short Wi-Fi drop.
        disconnectsWhenLost = defaults.object(forKey: Key.disconnectsWhenLost) as? Bool ?? false
        hasOnboarded = defaults.bool(forKey: Key.hasOnboarded)
        serverSort = ListSort(text: defaults.string(forKey: Key.serverSort))
        userSort = ListSort(text: defaults.string(forKey: Key.userSort))
        let parts = ConfigParts(rawValue: defaults.object(forKey: Key.exportParts) as? Int ?? 0).intersection(.all)
        exportParts = parts.isEmpty ? .all : parts
        // Only our own domain counts; the global list is the system choice.
        let own = defaults.persistentDomain(forName: Bundle.main.bundleIdentifier ?? "")?[Key.appleLanguages] as? [String]
        language = own?.first.flatMap { Language(rawValue: String($0.prefix(2))) } ?? .system
    }

    /// The general settings for a configuration file.
    func fileSettings(startsAtLogin: Bool) -> ConfigFile.Settings {
        ConfigFile.Settings(startAtLogin: startsAtLogin, disconnectOnQuit: disconnectsOnQuit,
                            disconnectWhenLost: disconnectsWhenLost,
                            showMenuBarIcon: showsMenuBarIcon, language: language.rawValue)
    }

    /// Takes over what a file sets and leaves the rest. Start at login is up to the caller.
    /// Returns true when the language changed.
    @discardableResult
    func apply(_ settings: ConfigFile.Settings) -> Bool {
        if let isOn = settings.showMenuBarIcon { showsMenuBarIcon = isOn }
        if let isOn = settings.disconnectOnQuit { disconnectsOnQuit = isOn }
        if let isOn = settings.disconnectWhenLost { disconnectsWhenLost = isOn }
        guard let code = settings.language, let new = Language(rawValue: code), new != language else { return false }
        language = new
        return true
    }
}
