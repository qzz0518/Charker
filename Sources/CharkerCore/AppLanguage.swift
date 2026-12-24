import Foundation

/// The language Charker itself runs in, kept where macOS keeps it: the
/// `AppleLanguages` key of the app's own defaults. System Settings › Language &
/// Region › Applications writes the same key, so both places always agree.
///
/// `Bundle.main` resolves its tables once per process, so a new choice shows
/// after Charker reopens.
public enum AppLanguage: String, CaseIterable, Sendable {
    case system
    case simplifiedChinese = "zh-Hans"
    case english = "en"

    private static let key = "AppleLanguages" as CFString

    /// The choice stored for the app alone; the Mac's own list does not count.
    public static func selected(
        in application: CFString = kCFPreferencesCurrentApplication
    ) -> AppLanguage {
        let languages = languages(of: application)
        return languages.isEmpty ? .system : shown(for: languages)
    }

    public func select(in application: CFString = kCFPreferencesCurrentApplication) {
        CFPreferencesSetAppValue(
            Self.key,
            self == .system ? nil : [rawValue] as CFArray,
            application
        )
        CFPreferencesAppSynchronize(application)
    }

    /// The language Charker will actually show for this choice.
    public var resolved: AppLanguage {
        self == .system ? Self.shown(for: Self.languages(of: kCFPreferencesAnyApplication)) : self
    }

    /// The first listed language Charker has, as `Bundle` picks it; English
    /// when it has none of them.
    static func shown(for languages: [String]) -> AppLanguage {
        for language in languages {
            switch Locale(identifier: language).language.languageCode?.identifier {
            case "zh", "yue": return .simplifiedChinese
            case "en": return .english
            default: continue
            }
        }
        return .english
    }

    private static func languages(of application: CFString) -> [String] {
        CFPreferencesCopyValue(
            key, application, kCFPreferencesCurrentUser, kCFPreferencesAnyHost
        ) as? [String] ?? []
    }
}
