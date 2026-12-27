import AppKit
import Combine

/// Real .app metadata, read off the main thread. No Spotlight permission,
/// application launch, hard-coded app identifiers or preference mutation.
@MainActor
final class InstalledApplicationCatalog: ObservableObject {
    @Published private(set) var applications: [ApplicationSelection.Application] = []
    @Published private(set) var hasScanned = false
    private var loading = false
    private var refreshRequested = false
    // Safari can be a Finder-hidden /Applications symlink on current macOS.
    // Discover its actual system application directory instead of assuming
    // every visible application has a non-hidden entry under /Applications.
    nonisolated static var defaultRoots: [URL] {
        ["/Applications", NSHomeDirectory() + "/Applications", "/System/Applications",
         "/System/Library/CoreServices/Applications", "/System/Cryptexes/App/System/Applications"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
    }
    private let roots: [URL]
    private let runningApplications: () -> [URL]
    init(roots: [URL] = InstalledApplicationCatalog.defaultRoots,
         runningApplications: @escaping () -> [URL] = { NSWorkspace.shared.runningApplications.compactMap(\.bundleURL) }) {
        self.roots = roots; self.runningApplications = runningApplications
    }
    func load() async {
        refreshRequested = true
        guard !loading else { return }
        loading = true
        defer { loading = false }
        repeat {
            refreshRequested = false
            let running = runningApplications()
            let roots = roots
            let scanned = await Task.detached(priority: .utility) {
                Self.scan(roots: roots, additional: running)
            }.value
            if scanned != applications { applications = scanned }
            ApplicationIconAsset.clearMissing()
            if !hasScanned { hasScanned = true }
        } while refreshRequested
    }

    nonisolated static func scan(roots: [URL], additional: [URL] = []) -> [ApplicationSelection.Application] {
        var candidates = additional
        for root in roots {
            guard let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            for case let url as URL in files where url.pathExtension.lowercased() == "app" { candidates.append(url) }
        }
        var byIdentifier: [String: ApplicationSelection.Application] = [:]
        for url in candidates {
            guard let app = ApplicationSelection.read(url), byIdentifier[app.bundleIdentifier] == nil else { continue }
            byIdentifier[app.bundleIdentifier] = app
        }
        return byIdentifier.values.sorted {
            let comparison = $0.name.localizedStandardCompare($1.name)
            return comparison == .orderedSame ? $0.url.path < $1.url.path : comparison == .orderedAscending
        }
    }
}
