import AppKit

@MainActor
enum KeylineReleasePage {
    static let url = URL(string: "https://software.liruidi.top/#keyline-title")!

    static func open() {
        if NSWorkspace.shared.open(url) { return }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = L10n.key("无法打开下载页面")
        alert.addButton(withTitle: L10n.key("好"))
        alert.runModal()
    }
}
