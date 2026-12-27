#if DEBUG
import AppKit
import Combine

@MainActor enum ApplicationCatalogSelfTest {
    static func run() async -> Bool {
        func print(_ text: String) { FileHandle.standardError.write(Data((text + "\n").utf8)) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let catalog = InstalledApplicationCatalog(roots: [root], runningApplications: { [] })
            await catalog.load()
            guard catalog.applications.isEmpty else { return false }
            let contents = root.appendingPathComponent("New Editor.app/Contents")
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            let data = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "test.keyline.new-editor", "CFBundleName": "New Editor"], format: .xml, options: 0)
            try data.write(to: contents.appendingPathComponent("Info.plist"))
            await catalog.load()
            guard catalog.applications.map(\.bundleIdentifier) == ["test.keyline.new-editor"] else {
                print("FAIL: same catalog must discover application installed after its first load"); return false
            }
            var publications = 0
            let subscription = catalog.objectWillChange.sink { publications += 1 }
            await catalog.load()
            guard publications == 0 else {
                print("FAIL: unchanged refresh redraws the entire warm application list"); return false
            }
            withExtendedLifetime(subscription) {}
            try FileManager.default.removeItem(at: contents.deletingLastPathComponent())
            await catalog.load()
            guard catalog.applications.isEmpty else { print("FAIL: removed application remains cached"); return false }
            print("PASS: warm refresh publishes no view changes; install and uninstall appear without restarting Keyline")
            return true
        } catch { print("FAIL: \(error)"); return false }
    }
}
#endif
