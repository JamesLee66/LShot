import Foundation

/// Central 12-language catalog registry backed by compile-time exhaustive `switch` functions
/// (no `default:` allowed in any language translator) plus precomputed O(1) lookup tables.
public enum LocalizationCatalogs {
    public static let english: [L10nKey: String] = buildTable(using: translateEN)

    private static let allTables: [SupportedLanguage: [L10nKey: String]] = {
        var result: [SupportedLanguage: [L10nKey: String]] = [:]
        for lang in SupportedLanguage.allCases {
            result[lang] = buildTable(for: lang)
        }
        return result
    }()

    public static func table(for language: SupportedLanguage) -> [L10nKey: String]? {
        allTables[language]
    }

    private static func buildTable(for language: SupportedLanguage) -> [L10nKey: String] {
        switch language {
        case .en: return english
        case .zhHans: return buildTable(using: translateZHHans)
        case .zhHant: return buildTable(using: translateZHHant)
        case .ja: return buildTable(using: translateJA)
        case .ko: return buildTable(using: translateKO)
        case .es: return buildTable(using: translateES)
        case .fr: return buildTable(using: translateFR)
        case .de: return buildTable(using: translateDE)
        case .pt: return buildTable(using: translatePT)
        case .ru: return buildTable(using: translateRU)
        case .it: return buildTable(using: translateIT)
        case .tr: return buildTable(using: translateTR)
        }
    }

    private static func buildTable(using translator: (L10nKey) -> String) -> [L10nKey: String] {
        var dict = [L10nKey: String](minimumCapacity: L10nKey.allCases.count)
        for key in L10nKey.allCases {
            dict[key] = translator(key)
        }
        return dict
    }
}
