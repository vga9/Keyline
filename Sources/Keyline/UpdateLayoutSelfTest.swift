import SwiftUI

enum UpdateLayoutElement: String, CaseIterable {
    case navigation, about, version, button, status, support
}

extension View {
    func updateLayoutProbe(_ element: UpdateLayoutElement) -> some View {
#if DEBUG
        modifier(UpdateLayoutProbe(element: element))
#else
        self
#endif
    }
}

#if DEBUG
import AppKit

private struct UpdateLayoutProbeKey: EnvironmentKey {
    static let defaultValue: ((UpdateLayoutElement, CGRect?) -> Void)? = nil
}

private extension EnvironmentValues {
    var updateLayoutReport: ((UpdateLayoutElement, CGRect?) -> Void)? {
        get { self[UpdateLayoutProbeKey.self] }
        set { self[UpdateLayoutProbeKey.self] = newValue }
    }
}

private struct UpdateLayoutProbe: ViewModifier {
    @Environment(\.updateLayoutReport) private var report
    let element: UpdateLayoutElement

    func body(content: Content) -> some View {
        if let report {
            content.onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                report(element, frame)
            }
            .onDisappear { report(element, nil) }
        } else {
            content
        }
    }
}

@MainActor
enum UpdateLayoutSelfTest {
    static func run() async -> Bool {
        let lastLanguage = AppLanguage.previewLanguage
        defer { AppLanguage.previewLanguage = lastLanguage }
        let captureDirectory = ProcessInfo.processInfo.environment["KEYLINE_UPDATE_LAYOUT_CAPTURE_DIR"]
        var passed = true
        for (language, width) in [(AppLanguage.simplifiedChinese, 960.0), (.traditionalChinese, 960), (.english, 820)] {
            AppLanguage.previewLanguage = language
            let (results, source) = AsyncStream<Result<Data, URLError>>.makeStream()
            var opens = 0
            let model = KeylineUpdateCheck(installedBuild: "12499", read: {
                var reads = results.makeAsyncIterator()
                guard let result = await reads.next() else { throw URLError(.cancelled) }
                return try result.get()
            }, openReleasePage: { opens += 1 })
            var frames: [UpdateLayoutElement: CGRect] = [:]
            let settings = KeylineSettingsView(console: ConsoleViewModel(), remote: .chromecast,
                page: .constant(KeylineSettingsView.generalPage), updateCheck: model, showError: { _ in }, showDonation: {})
                .background(Color(nsColor: .windowBackgroundColor))
                .environment(\.updateLayoutReport) { frames[$0] = $1 }
            let bounds = NSRect(x: 0, y: 0, width: width, height: 740)
            let host = NSHostingView(rootView: settings)
            host.appearance = NSAppearance(named: .darkAqua)
            let window = NSWindow(contentRect: bounds, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            host.frame = bounds
            defer { window.close() }

            func scrollView(in view: NSView) -> NSScrollView? {
                if let scroll = view as? NSScrollView { return scroll }
                return view.subviews.lazy.compactMap { scrollView(in: $0) }.first
            }
            func settle() async {
                host.layoutSubtreeIfNeeded()
                try? await Task.sleep(for: .milliseconds(100))
                host.layoutSubtreeIfNeeded()
            }
            await settle()
            guard let scroll = scrollView(in: host) else { return false }
            scroll.contentView.scroll(to: NSPoint(x: 0, y: 105))
            scroll.reflectScrolledClipView(scroll.contentView)
            await settle()
            let offset = scroll.contentView.bounds.origin
            let stableElements = UpdateLayoutElement.allCases.filter { $0 != .status }
            let initial = frames
            func capture(_ name: String, expected: KeylineUpdateCheck.State, expectedOpens: Int) async -> Bool {
                await settle()
                let unchanged = stableElements.allSatisfy { element in
                    guard let old = initial[element], let new = frames[element] else { return false }
                    return [old.minX - new.minX, old.minY - new.minY, old.width - new.width, old.height - new.height]
                        .allSatisfy { abs($0) < 0.5 }
                }
                let geometry = UpdateLayoutElement.allCases.compactMap { element in
                    frames[element].map { "\(element.rawValue)=\($0)" }
                }.joined(separator: " ")
                let feedbackFits: Bool
                if expected == .idle {
                    feedbackFits = frames[.status] == nil
                } else if let status = frames[.status], let version = frames[.version], let row = frames[.about] {
                    feedbackFits = status.width > 20 && (12...17).contains(status.height)
                        && abs(status.minX - row.minX - 16) < 0.5
                        && status.maxX < version.minX - 8
                        && status.maxY <= row.maxY - 12
                } else {
                    feedbackFits = false
                }
                let matched = unchanged && feedbackFits && abs(scroll.contentView.bounds.minY - offset.y) < 0.5
                    && model.state == expected && opens == expectedOpens
                FileHandle.standardOutput.write(Data("[UPDATE-LAYOUT] \(matched ? "PASS" : "FAIL") \(language.rawValue) \(name) width=\(width) scroll=\(scroll.contentView.bounds.minY) \(geometry)\n".utf8))
                if let captureDirectory {
                    guard let bitmap = host.bitmapImageRepForCachingDisplay(in: bounds) else { return false }
                    host.cacheDisplay(in: bounds, to: bitmap)
                    let file = URL(fileURLWithPath: captureDirectory).appendingPathComponent("\(language.rawValue)-\(name).png")
                    guard let data = bitmap.representation(using: .png, properties: [:]),
                          (try? data.write(to: file)) != nil else { return false }
                }
                return matched
            }
            func payload(_ build: Int) -> Result<Data, URLError> {
                .success(Data(#"{"app":"keyline","version":"1.3.1","build":"\#(build)"}"#.utf8))
            }

            let idle = await capture("idle", expected: .idle, expectedOpens: 0)
            let work = Task { await model.check() }
            await Task.yield()
            let checking = await capture("checking", expected: .checking, expectedOpens: 0)
            source.yield(payload(12495))
            await work.value
            let current = await capture("current", expected: .current, expectedOpens: 0)
            source.yield(.failure(URLError(.notConnectedToInternet)))
            await model.check()
            let unavailable = await capture("unavailable", expected: .unavailable, expectedOpens: 0)
            source.yield(payload(12500))
            await model.check()
            let handedOff = await capture("handoff", expected: .idle, expectedOpens: 1)
            let navigation = await PrivacyNavigationSelfTest.run(model: model, width: width, language: language)
            passed = passed && navigation
            passed = passed && idle && checking && current && unavailable && handedOff
        }
        return passed
    }
}
#endif
