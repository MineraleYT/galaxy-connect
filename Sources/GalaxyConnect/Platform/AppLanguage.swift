import SwiftUI

/// The app's language, chosen in General. Stored as AppleLanguages in the app's
/// own defaults, as Language & Region in System Settings does per app, so macOS
/// applies it at the next launch.
enum AppLanguage: String, CaseIterable, Identifiable {
    case system, italian = "it", english = "en"
    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .system: "Sistema"
        // Each language in its own name, as in System Settings.
        case .italian: "Italiano"
        case .english: "English"
        }
    }

    private static let key = "AppleLanguages"

    /// The choice saved in the app's own defaults (not the system-wide list).
    static var saved: AppLanguage {
        let domain = UserDefaults.standard.persistentDomain(forName: Bundle.main.bundleIdentifier ?? "") ?? [:]
        guard let first = (domain[key] as? [String])?.first else { return .system }
        return allCases.first { $0 != .system && first.hasPrefix($0.rawValue) } ?? .system
    }

    /// What the running app was started with: a different choice needs a restart.
    static let atLaunch = saved

    static func save(_ language: AppLanguage) {
        if language == .system {
            UserDefaults.standard.removeObject(forKey: key)
        } else {
            UserDefaults.standard.set([language.rawValue], forKey: key)
        }
    }
}
