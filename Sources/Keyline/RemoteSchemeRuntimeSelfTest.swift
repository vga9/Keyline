#if DEBUG
import Foundation
import CoreGraphics

@MainActor
enum RemoteSchemeRuntimeSelfTest {
    static func run() -> Bool {
        var checks = 0, failures = 0
        func check(_ value: @autoclosure () -> Bool, _ label: String) {
            checks += 1
            if !value() { failures += 1; FileHandle.standardError.write(Data("[ROUTING-TEST] FAIL \(label)\n".utf8)) }
        }
        let suite = "local.keyline.routing-test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let priorProvider = RemoteSchemeRuntime.foregroundBundleProvider
        defer {
            RemoteSchemeRuntime.store = nil
            RemoteSchemeRuntime.foregroundBundleProvider = priorProvider
            defaults.removePersistentDomain(forName: suite)
        }
        defaults.set("codex", forKey: AppStorage.remoteControlModeKey)
        let store = RemoteSchemeStore(defaults: defaults, preferenceDomain: suite)
        RemoteSchemeRuntime.store = store
        RemoteSchemeRuntime.foregroundBundleProvider = { "com.apple.Terminal" }
        let global = store.global!.id
        let codex = store.schemes.first { $0.preset == .codex }!.id
        check(RemoteSchemeRuntime.needsCapture(.chromecast), "unmatched Google remains captured for suppression")
        check(!RemoteSchemeRuntime.allowsForeground, "unmatched app cannot receive mappings")
        check(RemoteSchemeRuntime.voiceShortcut == nil, "unmatched app cannot start remote voice")
        RemoteSchemeRuntime.foregroundBundleProvider = { "com.openai.codex" }
        check(RemoteSchemeRuntime.needsCapture(.chromecast), "migrated Codex Google plan captures")
        check(RemoteSchemeRuntime.allowsForeground, "matched enabled application permits its configured input")
        check(RemoteSchemeRuntime.voiceShortcut != nil, "voice resolves from matched scheme")
        check(store.global?.enabled == false, "reproduce reported global-off configuration")
        check(RemoteSchemeRuntime.binding(remote: .chromecast, button: "08") == .media(SystemMediaShortcut(key: .mute)),
              "global off does not disable Codex's own mute binding")
        check(store.activityTitle(for: "com.openai.codex", remote: .chromecast) == "当前生效：Codex",
              "status identifies enabled app rather than selected disabled global")
        check(store.activityTitle(for: "com.apple.Terminal", remote: .chromecast) == "当前无匹配方案 · 按键已停用",
              "unmatched status does not invent a hidden native scheme")
        check(store.resolve(remote: .chromecast, button: "08", bundleIdentifier: "com.apple.Terminal") == .disabled,
              "unmatched mute cannot fall back to OS or a hidden scheme")
        check(RemoteSchemeRuntime.binding(remote: .chromecast, button: "01") == .disabled,
              "current default Codex power binding cannot synthesize lock screen")

        let modifier = ShortcutRecordingSupport.make(keyCode: KeyboardModifier.rightOption.keyCode, flags: [])
        check(store.setBinding(.shortcut(modifier), button: "voice", remote: .chromecast, scheme: codex), "voice editing enters live repository")
        check(RemoteSchemeRuntime.voiceShortcut == modifier,
              "microphone button resolves ordinary shortcut without a capture mode")
        RemoteSchemeRuntime.selectedRemote = .chromecast
        check(store.setBinding(.inherit, button: "03", remote: .chromecast, scheme: codex), "mixed inherit and custom works with global off")
        check(RemoteSchemeRuntime.binding(remote: .chromecast, button: "03") == .disabled, "unavailable inherited binding is suppressed")
        check(RemoteSchemeRuntime.binding(remote: .chromecast, button: "08") == .media(SystemMediaShortcut(key: .mute)), "explicit app binding remains independent")
        check(RemoteSchemeRuntime.needsCapture(.chromecast), "mixed plan remains exclusive")
        check(store.update(global) { $0.enabled = true }, "enable unique global")
        check(RemoteSchemeRuntime.binding(remote: .chromecast, button: "03") == .shortcut(ShortcutRecordingSupport.make(keyCode: 126, flags: [])), "inherited key resolves enabled global")
        check(store.update(global) { $0.enabled = false }, "global can be disabled without rejecting partial inherit")
        check(RemoteSchemeRuntime.binding(remote: .chromecast, button: "03") == .disabled, "global disable immediately suppresses inherited key")
        check(store.update(codex) { $0.bindings = [:] }, "all inherit is valid")
        check(store.activityTitle(for: "com.openai.codex", remote: .chromecast) == "当前生效：Codex · 未设置有效绑定", "all-disabled effective plan does not claim native")
        check(store.clear(codex), "clear suppresses bindings")
        check(RemoteSchemeRuntime.needsCapture(.chromecast) && RemoteSchemeRuntime.voiceShortcut == nil, "disabled plan cannot open voice")
        check(store.update(codex) { $0.enabled = false }, "disable app")
        check(RemoteSchemeRuntime.needsCapture(.chromecast) && !RemoteSchemeRuntime.allowsForeground, "all schemes off captures without dispatch")
        for remote in SupportedRemoteID.allCases {
            for button in RemoteProfiles.buttons(for: remote).filter(\.remappable) {
                check(RemoteSchemeRuntime.binding(remote: remote, button: button.id) == .disabled, "every unmatched \(remote.rawValue)/\(button.id) is suppressed")
            }
        }
        check(store.update(global) { $0.enabled = true }, "global on again")
        RemoteSchemeRuntime.foregroundBundleProvider = { "com.apple.Safari" }
        check(RemoteSchemeRuntime.needsCapture(.chromecast) && RemoteSchemeRuntime.allowsForeground, "global fallback applies to other app")
        if let copy = store.duplicate(global),
           let safari = store.schemes.first(where: { $0.preset == .browser })?.id {
            let key = ShortcutRecordingSupport.make(keyCode: 40, flags: [])
            check(store.setBinding(.shortcut(key), button: "03", remote: .chromecast, scheme: copy) &&
                  store.update(copy) { $0.enabled = true }, "switch runtime to an edited default copy")
            check(store.update(safari) { $0.enabled = true } &&
                  store.setBinding(.disabled, button: "03", remote: .chromecast, scheme: safari) &&
                  RemoteSchemeRuntime.binding(remote: .chromecast, button: "03") == .disabled,
                  "Safari explicit disable wins over the switched default")
            check(store.inheritAllBindings(codex) && store.update(codex) { $0.enabled = true }, "enable a second application with inheritance")
            RemoteSchemeRuntime.foregroundBundleProvider = { "com.openai.codex" }
            check(RemoteSchemeRuntime.binding(remote: .chromecast, button: "03") == .shortcut(key), "Codex inherits the switched default")
            RemoteSchemeRuntime.foregroundBundleProvider = { "example.unmatched" }
            check(RemoteSchemeRuntime.binding(remote: .chromecast, button: "03") == .shortcut(key), "unmatched foreground uses the switched default")
            RemoteSchemeRuntime.foregroundBundleProvider = { ProductIdentity.bundleIdentifier }
            check(!RemoteSchemeRuntime.allowsForeground && RemoteSchemeRuntime.binding(remote: .chromecast, button: "03") == .disabled,
                  "Keyline foreground still suppresses the enabled default")
        } else { check(false, "switched default and Safari fixture exist") }
        var notifications = 0
        let observer = NotificationCenter.default.addObserver(forName: RemoteSchemeRuntime.physicalButtonNotification, object: nil, queue: nil) { note in
            if note.userInfo?["button"] as? String == "03" { notifications += 1 }
        }
        RemoteSchemeRuntime.notify(remote: .chromecast, button: "03", down: true)
        RemoteSchemeRuntime.notify(remote: .chromecast, button: "03", down: false)
        NotificationCenter.default.removeObserver(observer)
        check(notifications == 2, "physical down/up produces distinct UI events without posting keys")
        FileHandle.standardOutput.write(Data("[ROUTING-TEST] \(checks - failures)/\(checks); no hardware or synthetic key injection\n".utf8))
        return failures == 0
    }
}
#endif
