import AppKit
import UniformTypeIdentifiers

/// Metadata-only application selection. Never launches the selected executable.
@MainActor
enum ApplicationSelection {
    struct Application: Identifiable, Hashable, Sendable {
        var id: String { url.path }
        let url: URL
        let bundleIdentifier: String
        let name: String
    }
    static func configure(_ panel: NSOpenPanel) {
        panel.allowedContentTypes = [.applicationBundle]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.treatsFilePackagesAsDirectories = false
        panel.allowsMultipleSelection = false
    }
    nonisolated static func read(_ url: URL) -> Application? {
        let url = url.standardizedFileURL.resolvingSymlinksInPath()
        var directory: ObjCBool = false
        guard url.isFileURL, url.pathExtension.lowercased() == "app",
              FileManager.default.fileExists(atPath: url.path, isDirectory: &directory), directory.boolValue,
              let bundle = Bundle(url: url), let id = bundle.bundleIdentifier,
              RemoteSchemeStore.isValidBundleIdentifier(id) else { return nil }
        let candidates = [bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String,
                          bundle.object(forInfoDictionaryKey: "CFBundleName") as? String,
                          url.deletingPathExtension().lastPathComponent]
        let name = id == "com.openai.codex" ? "Codex" :
            candidates.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }!
        return Application(url: url, bundleIdentifier: id, name: name)
    }
    static func schemeName(appName: String) -> String {
        guard appName.count > 24 else { return appName }
        return String(appName.prefix(23)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }
}

/// One user selection commits once, including repeated delivery.
/// Closing the chooser never deletes an already saved scheme.
@MainActor
struct ApplicationSchemeImport {
    private(set) var savedID: UUID?
    mutating func save(_ application: ApplicationSelection.Application, name: String, store: RemoteSchemeStore) -> UUID? {
        if let savedID { return savedID }
        savedID = store.create(name: name, scope: .application(bundleIdentifier: application.bundleIdentifier, name: String(application.name.prefix(120))))
        return savedID
    }
}
