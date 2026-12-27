import AppKit

/// Resolve installed applications by bundle identifier, never by a guessed display name.
/// Icons are read locally; choosing an application does not execute it or store its path.
@MainActor
enum ApplicationIconAsset {
    private static let cache = NSCache<NSString, NSImage>()
    private static let pathCache = NSCache<NSURL, NSImage>()
    private static let missing = NSCache<NSString, NSNumber>()

    static func image(at url: URL) -> NSImage {
        if let cached = pathCache.object(forKey: url as NSURL) { return cached }
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        pathCache.setObject(icon, forKey: url as NSURL)
        return icon
    }

    static func remember(_ url: URL, bundleIdentifier: String) {
        guard Bundle(url: url)?.bundleIdentifier == bundleIdentifier else { return }
        let key = bundleIdentifier as NSString
        cache.setObject(image(at: url), forKey: key)
        missing.removeObject(forKey: key)
    }

    /// Called after a fresh application catalog scan so newly installed apps
    /// can resolve their icon once, without repeating directory scans on every
    /// sidebar selection.
    static func clearMissing() {
        missing.removeAllObjects()
    }

    static func image(for bundleIdentifier: String) -> NSImage? {
        let key = bundleIdentifier as NSString
        if let image = cache.object(forKey: key) { return image }
        if missing.object(forKey: key) != nil { return nil }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier),
           Bundle(url: url)?.bundleIdentifier == bundleIdentifier {
            remember(url, bundleIdentifier: bundleIdentifier)
            return cache.object(forKey: key)
        }
        // Newly installed/unregistered apps may not yet be in Launch Services.
        for directory in ["/Applications", NSHomeDirectory() + "/Applications", "/System/Applications"] {
            let urls = (try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: directory),
                includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
            if let url = urls.first(where: { $0.pathExtension == "app" && Bundle(url: $0)?.bundleIdentifier == bundleIdentifier }) {
                remember(url, bundleIdentifier: bundleIdentifier)
                return cache.object(forKey: key)
            }
        }
        missing.setObject(NSNumber(value: true), forKey: key)
        return nil
    }
}
