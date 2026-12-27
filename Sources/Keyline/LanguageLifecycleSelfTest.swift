#if DEBUG
import AppKit
import Foundation

@MainActor
enum LanguageLifecycleSelfTest {
    static func run() -> Bool {
        var checks = 0, failures = 0
        func check(_ value: @autoclosure () -> Bool, _ name: String) {
            checks += 1
            if !value() { failures += 1; FileHandle.standardError.write(Data("[LANGUAGE-TEST] FAIL \(name)\n".utf8)) }
        }
        let catalogModifier = ShortcutInputCatalog.entry(for: .keyboard(KeyboardModifier.leftCommand.keyCode))!
        let prior = AppLanguage.previewLanguage
        AppLanguage.previewLanguage = .simplifiedChinese
        var observed = [AppLanguage](), menuTitles = [String]()
        let target = NSObject()
        let action = NSSelectorFromString("fixture")
        let observer = NotificationCenter.default.addObserver(forName: KeylinePreferences.changed, object: nil, queue: nil) { _ in
            observed.append(AppLanguage.selected)
            MainActor.assumeIsolated {
                let built = StatusMenu.make(target: target, login: action, settings: action, about: action, quit: action)
                menuTitles.append(built.menu.items[1].title)
            }
        }
        defer {
            NotificationCenter.default.removeObserver(observer)
            AppLanguage.previewLanguage = prior
        }
        AppLanguage.selected = .english
        check(catalogModifier.title == "Left Command (⌘)", "catalog entry resolves modifier language at presentation time")
        check(observed == [.english], "language change publishes once after changing selection")
        check(menuTitles == [L10n.key("设置…")], "menu presentation receives same language change as settings")
        AppLanguage.selected = .english
        check(observed.count == 1, "reselecting language is silent, no feedback loop")
        AppLanguage.selected = .traditionalChinese
        check(catalogModifier.title == "左 Command (⌘)", "previously initialized catalog follows live language changes")
        check(observed == [.english, .traditionalChinese], "another UI entry follows identical publication path")
        AppLanguage.selected = .system
        check(observed.last == .system && observed.count == 3, "system language selection uses same path")
        check(menuTitles.count == 3 && menuTitles.last == L10n.key("设置…"), "all real language changes reach presentation")
        FileHandle.standardOutput.write(Data("[LANGUAGE-TEST] \(checks - failures)/\(checks); preview language only, no production preferences or app restart\n".utf8))
        return failures == 0
    }
}
#endif
