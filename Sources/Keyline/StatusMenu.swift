import AppKit

/// Left click opens the workspace; right click exposes secondary destinations.
@MainActor
enum StatusMenu {
    enum ClickAction { case openWindow, showMenu }

    static func clickAction(for type: NSEvent.EventType?) -> ClickAction {
        type == .rightMouseUp ? .showMenu : .openWindow
    }

    static func configure(button: NSButton, target: AnyObject, action: Selector) {
        button.target = target
        button.action = action
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
    }

    static func workspaceOpenConfiguration() -> NSWorkspace.OpenConfiguration {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.createsNewApplicationInstance = false
        configuration.allowsRunningApplicationSubstitution = false
        configuration.addsToRecentItems = false
        return configuration
    }

    /// A status-button click does not activate its owning application. Ask the
    /// system to open this installation, then let the native reopen delegate
    /// present the retained window. If that bundle is no longer on disk (for
    /// example after the app was moved to /Applications while this process kept
    /// running), or the system open fails, present the retained in-process
    /// window instead of calling an open that would only raise a Finder alert.
    /// Never call this from show/reopen or a timer.
    enum WorkspaceOpenTarget: Equatable { case systemOpen, inProcess }

    static func workspaceOpenTarget(bundleURL: URL,
                                    exists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }) -> WorkspaceOpenTarget {
        exists(bundleURL) ? .systemOpen : .inProcess
    }

    static func openWorkspace(activateInProcess: @escaping @MainActor () -> Void) {
        openWorkspace(bundleURL: Bundle.main.bundleURL, activateInProcess: activateInProcess)
    }

    static func openWorkspace(
        bundleURL: URL,
        exists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) },
        systemOpen: (_ url: URL, _ configuration: NSWorkspace.OpenConfiguration,
                     _ completion: @escaping @Sendable (NSRunningApplication?, Error?) -> Void) -> Void = {
            NSWorkspace.shared.openApplication(at: $0, configuration: $1, completionHandler: $2)
        },
        activateInProcess: @escaping @MainActor () -> Void
    ) {
        switch workspaceOpenTarget(bundleURL: bundleURL, exists: exists) {
        case .inProcess:
            activateInProcess()
        case .systemOpen:
            systemOpen(bundleURL, workspaceOpenConfiguration()) { _, error in
                guard let error = error as NSError? else { return }
                Log.write("[WINDOW] System open failed domain=\(error.domain) code=\(error.code); showing retained window in process")
                DispatchQueue.main.async {
                    activateInProcess()
                }
            }
        }
    }

    static func make(target: AnyObject, login: Selector,
                     settings: Selector, about: Selector, quit: Selector) -> (menu: NSMenu, login: NSMenuItem) {
        let menu = NSMenu()
        func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
            let item = NSMenuItem(title: L10n.key(title), action: action, keyEquivalent: key)
            item.target = target
            return item
        }
        let launch = item("登录时启动", login)
        menu.addItem(launch)
        let preferences = item("设置…", settings, key: ",")
        let information = item("关于…", about)
        for (entry, symbol) in [(preferences, "gearshape"), (information, "info.circle")] {
            entry.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            entry.image?.size = NSSize(width: 16, height: 16)
            entry.image?.isTemplate = true
            menu.addItem(entry)
        }
        menu.addItem(.separator())
        menu.addItem(item("退出 Keyline", quit, key: "q"))
        return (menu, launch)
    }
}
