import SwiftUI
#if DEBUG
import AppKit
#endif

/// The navigation and scrolling content share a column, not a scrolling ancestor.
struct PinnedSettingsLayout<Navigation: View, Content: View>: View {
    @ViewBuilder let navigation: () -> Navigation
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            navigation()
                .frame(maxWidth: 700, alignment: .leading)
                .padding(.horizontal, 36).padding(.top, 34).padding(.bottom, 26)
                .frame(maxWidth: .infinity)
            ScrollView {
                content()
                    .frame(maxWidth: 700, alignment: .leading)
                    .padding(.horizontal, 36).padding(.bottom, 30)
                    .frame(maxWidth: .infinity, alignment: .top)
            }
        }
    }
}

#if DEBUG
private final class SettingsLayoutReference {
    weak var view: NSView?
}

private struct SettingsLayoutProbe: NSViewRepresentable {
    let reference: SettingsLayoutReference
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        reference.view = view
        return view
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

enum SettingsLayoutSelfTest {
    /// Scroll the real AppKit-backed SwiftUI container, without creating the app controller.
    @MainActor static func layoutSelfTest() -> Bool {
        var failures = 0
        for width in [CGFloat(820), 1000] {
            let navigation = SettingsLayoutReference(), content = SettingsLayoutReference()
            let fixture = PinnedSettingsLayout {
                Text("Navigation").padding(10).background(SettingsLayoutProbe(reference: navigation))
            } content: {
                VStack(spacing: 0) {
                    Text("Content").background(SettingsLayoutProbe(reference: content))
                    ForEach(0..<40) { index in Text("Row \(index)").frame(height: 40) }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            let host = NSHostingView(rootView: fixture)
            host.frame = NSRect(x: 0, y: 0, width: width, height: 560)
            let window = NSWindow(contentRect: host.bounds, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.contentView = nil; window.close() }
            host.layoutSubtreeIfNeeded()
            func scrollView(in view: NSView) -> NSScrollView? {
                if let scroll = view as? NSScrollView { return scroll }
                return view.subviews.lazy.compactMap { scrollView(in: $0) }.first
            }
            guard let scroll = scrollView(in: host), let nav = navigation.view, let body = content.view else {
                failures += 1; continue
            }
            let navBefore = nav.convert(NSPoint.zero, to: host), contentBefore = body.convert(NSPoint.zero, to: host)
            scroll.contentView.scroll(to: NSPoint(x: 0, y: 320))
            scroll.reflectScrolledClipView(scroll.contentView)
            host.layoutSubtreeIfNeeded()
            let navAfter = nav.convert(NSPoint.zero, to: host), contentAfter = body.convert(NSPoint.zero, to: host)
            let passed = abs(navBefore.y - navAfter.y) < 0.5 && abs(contentBefore.y - contentAfter.y) > 200
            if !passed { failures += 1 }
            FileHandle.standardOutput.write(Data("[PINNED-SETTINGS] \(passed ? "PASS" : "FAIL") width=\(width) navigationDelta=\(navAfter.y-navBefore.y) contentDelta=\(contentAfter.y-contentBefore.y)\n".utf8))
        }
        return failures == 0
    }
}
#endif
