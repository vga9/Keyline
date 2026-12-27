import Foundation

enum AppLanguage: String, CaseIterable {
    case system
    case simplifiedChinese = "zh-Hans"
    case traditionalChinese = "zh-Hant"
    case english = "en"

    #if DEBUG
    static var previewLanguage: AppLanguage?
    #endif
    static let defaultsKey = "keyline.appLanguage"

    static var selected: AppLanguage {
        get {
            #if DEBUG
            if let previewLanguage { return previewLanguage }
            #endif
            guard let raw = UserDefaults.standard.string(forKey: defaultsKey),
                  let language = AppLanguage(rawValue: raw) else {
                return .system
            }
            return language
        }
        set {
            precondition(Thread.isMainThread)
            guard selected != newValue else { return }
            #if DEBUG
            if previewLanguage != nil {
                previewLanguage = newValue
                NotificationCenter.default.post(name: KeylinePreferences.changed, object: nil)
                return
            }
            #endif
            UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey)
            Log.write("[LANGUAGE] selected=\(newValue.rawValue); publishing live presentation change")
            NotificationCenter.default.post(name: KeylinePreferences.changed, object: nil)
        }
    }

    var languageCode: String {
        switch self {
        case .system:
            let preferred = Locale.preferredLanguages.first ?? "zh-Hans"
            if preferred.hasPrefix("zh-Hant") || preferred.hasPrefix("zh-TW") || preferred.hasPrefix("zh-HK") { return "zh-Hant" }
            return preferred.hasPrefix("zh") ? "zh-Hans" : "en"
        default: return rawValue
        }
    }
    var locale: Locale { Locale(identifier: languageCode) }

    var usesEnglish: Bool {
        switch self {
        case .english:
            return true
        case .simplifiedChinese, .traditionalChinese:
            return false
        case .system:
            return !(Locale.preferredLanguages.first ?? "zh-Hans").hasPrefix("zh")
        }
    }
}

enum L10n {
    private static let cacheLock = NSLock()
    private static var keyCache: [String: String] = [:]

    static func key(_ value: String) -> String {
        let languageCode = AppLanguage.selected.languageCode
        let cacheKey = languageCode + "\u{0}" + value
        if let cached = cacheLock.withLock({ keyCache[cacheKey] }) { return cached }
        let localized: String
        if let path = Bundle.main.path(forResource: languageCode, ofType: "lproj"),
           let bundle = Bundle(path: path) {
            localized = bundle.localizedString(forKey: value, value: value, table: "Localizable")
        } else {
            localized = value
        }
        cacheLock.withLock { keyCache[cacheKey] = localized }
        return localized
    }
    static func text(_ simplifiedChinese: String, _ english: String) -> String {
        if AppLanguage.selected.usesEnglish { return english }
        return AppLanguage.selected.languageCode == "zh-Hant"
            ? (simplifiedChinese.applyingTransform(StringTransform("Hans-Hant"), reverse: false) ?? simplifiedChinese)
            : simplifiedChinese
    }
}

/// Shared presentation invalidation; language changes do not restart the app.
enum KeylinePreferences { static let changed = Notification.Name("Keyline.preferencesChanged") }
