import Foundation

enum WidgetLocalization {
    /// The bundle for a pinned app language, or the main bundle when
    /// following the system.
    static func bundle(language: String) -> Bundle {
        guard language != "system", !language.isEmpty,
              let path = Bundle.main.path(forResource: language, ofType: "lproj"),
              let bundle = Bundle(path: path) else {
            return .main
        }
        return bundle
    }

    static func string(_ key: String, language: String) -> String {
        guard language != "system", !language.isEmpty,
              let path = Bundle.main.path(forResource: language, ofType: "lproj"),
              let bundle = Bundle(path: path) else {
            return Bundle.main.localizedString(forKey: key, value: key, table: nil)
        }
        return bundle.localizedString(forKey: key, value: key, table: nil)
    }

    /// Locale for what a widget formats itself (shares, times): the pinned
    /// app language, else the device's locale when its language and script
    /// are the ones the widget's strings resolved to, else that language, as
    /// `AppLocalization.formattingLocale` does in the app. A widget showing
    /// English on a phone set to a language Conduit doesn't ship keeps
    /// English times beside its English words.
    static func locale(language: String, shown: String? = Bundle.main.preferredLocalizations.first,
                       device: Locale = .current) -> Locale {
        // A pinned language the bundle no longer ships falls back to the
        // system's, as `string` does, so words and numbers agree.
        if language != "system", !language.isEmpty,
           Bundle.main.path(forResource: language, ofType: "lproj") != nil {
            return Locale(identifier: language)
        }
        guard let shown else { return device }
        let deviceLanguage = Locale.Language(identifier: device.language.maximalIdentifier)
        let ui = Locale.Language(identifier: Locale.Language(identifier: shown).maximalIdentifier)
        let same = deviceLanguage.languageCode == ui.languageCode && deviceLanguage.script == ui.script
        return same ? device : Locale(identifier: shown)
    }

    static func title(_ copy: WidgetTitleCopy, language: String) -> String {
        switch copy {
        case .cached(let value): value
        case .openConduit: string("Open Conduit", language: language)
        case .openConduitToRefresh: string("Open Conduit to refresh", language: language)
        case .resumeChat: string("Resume chat", language: language)
        }
    }
}
