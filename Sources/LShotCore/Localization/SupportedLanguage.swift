import Foundation

/// Top 12 global mainstream desktop languages supported natively out-of-the-box.
/// Falls back strictly to `.en` when system locale cannot be determined or is outside the 12 languages.
public enum SupportedLanguage: String, CaseIterable, Codable, Identifiable, Sendable {
    case en = "en"
    case zhHans = "zh-Hans"
    case zhHant = "zh-Hant"
    case ja = "ja"
    case ko = "ko"
    case es = "es"
    case fr = "fr"
    case de = "de"
    case pt = "pt"
    case ru = "ru"
    case it = "it"
    case tr = "tr"

    public var id: String { rawValue }

    /// Native autonym + localized clarity in language picker.
    public var nativeDisplayName: String {
        switch self {
        case .en: return "English"
        case .zhHans: return "简体中文"
        case .zhHant: return "繁體中文"
        case .ja: return "日本語"
        case .ko: return "한국어"
        case .es: return "Español"
        case .fr: return "Français"
        case .de: return "Deutsch"
        case .pt: return "Português"
        case .ru: return "Русский"
        case .it: return "Italiano"
        case .tr: return "Türkçe"
        }
    }

    public var locale: Locale {
        Locale(identifier: rawValue)
    }

    /// Resolves the best matching language from macOS `Locale.preferredLanguages` on initial install.
    /// Per ADR-15: checks primary system language first; if absent or unsupported, defaults strictly to `.en`.
    public static func matchSystemLanguage(from preferredLanguages: [String] = Locale.preferredLanguages) -> SupportedLanguage {
        guard let primary = preferredLanguages.first?.trimmingCharacters(in: .whitespacesAndNewlines),
              !primary.isEmpty else {
            return .en
        }
        return resolveIdentifier(primary) ?? .en
    }

    /// Parses a BCP-47 language identifier (e.g. "zh-Hans-CN", "zh-TW", "zh-HK", "pt-BR", "es-419", "en_US")
    /// into one of the 12 supported languages, or `nil` if unmatched.
    public static func resolveIdentifier(_ rawIdentifier: String) -> SupportedLanguage? {
        let normalized = rawIdentifier
            .replacingOccurrences(of: "_", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return nil }

        let lower = normalized.lowercased()
        if let exact = SupportedLanguage.allCases.first(where: { $0.rawValue.lowercased() == lower }) {
            return exact
        }

        let parts = lower.split(separator: "-").map(String.init)
        guard let lang = parts.first else { return nil }

        switch lang {
        case "en":
            return .en
        case "zh":
            // Explicit script tags first
            if parts.contains("hant") {
                return .zhHant
            }
            if parts.contains("hans") {
                return .zhHans
            }
            // Regional script inference
            if parts.contains("tw") || parts.contains("hk") || parts.contains("mo") {
                return .zhHant
            }
            return .zhHans
        case "ja":
            return .ja
        case "ko":
            return .ko
        case "es":
            return .es
        case "fr":
            return .fr
        case "de":
            return .de
        case "pt":
            return .pt
        case "ru":
            return .ru
        case "it":
            return .it
        case "tr":
            return .tr
        default:
            return nil
        }
    }
}
