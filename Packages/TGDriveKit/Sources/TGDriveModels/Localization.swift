import Foundation

/// Thread-safe localization helper backed by `Bundle.module` (`en.lproj` / `ru.lproj`).
/// Automatically respects the per-app language selected in iOS Settings -> TGDrive -> Language
/// (`Bundle.main.preferredLocalizations`).
public enum TGL10n {
    public static let supportedLanguageCodes: [String] = ["en", "ru"]

    /// Active language code resolved from iOS app bundle preferences ("en" or "ru").
    public static var currentLanguageCode: String {
        let preferred = Bundle.main.preferredLocalizations.first
            ?? Locale.preferredLanguages.first
            ?? "en"
        return normalize(languageCode: preferred)
    }

    /// Human-readable native display name of the currently active language (e.g. "English", "Русский").
    public static var currentLanguageDisplayName: String {
        switch currentLanguageCode {
        case "ru": return "Русский"
        default: return "English"
        }
    }

    /// Returns the localized string for `key` in the active iOS app language.
    public static func tr(_ key: String) -> String {
        tr(key, languageCode: currentLanguageCode)
    }

    /// Returns a formatted localized string for `key` in the active iOS app language.
    /// Uses `locale: nil` so integer placeholders (`%lld`) such as TCP ports, Telegram error codes,
    /// and message IDs never receive unwanted thousands grouping separators (e.g. `14,430`).
    public static func tr(_ key: String, _ args: CVarArg...) -> String {
        let format = tr(key, languageCode: currentLanguageCode)
        return String(format: format, locale: nil, arguments: args)
    }

    /// Returns the localized string for `key` for an explicit language code ("en" or "ru").
    /// Useful for deterministic unit tests and explicit locale previews.
    public static func tr(_ key: String, languageCode: String) -> String {
        let normalized = normalize(languageCode: languageCode)
        if let path = Bundle.module.path(forResource: normalized, ofType: "lproj"),
           let lprojBundle = Bundle(path: path) {
            return NSLocalizedString(key, tableName: "Localizable", bundle: lprojBundle, value: key, comment: "")
        }
        return NSLocalizedString(key, tableName: "Localizable", bundle: .module, value: key, comment: "")
    }

    /// Returns a formatted localized string for an explicit language code ("en" or "ru").
    public static func tr(_ key: String, languageCode: String, arguments: [CVarArg]) -> String {
        let format = tr(key, languageCode: languageCode)
        return String(format: format, locale: nil, arguments: arguments)
    }

    private static func normalize(languageCode: String) -> String {
        let lower = languageCode.lowercased()
        if lower.hasPrefix("ru") {
            return "ru"
        }
        return "en"
    }
}
