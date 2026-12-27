import AppKit
import SwiftUI

/// Alternate entry for named keys that may be intercepted by macOS before
/// the recorder sees them. All choices go through the same binding validation.
struct ShortcutChoiceGroup: Equatable {
    let title: String
    let choices: [RecordedShortcut]

    static func groups() -> [ShortcutChoiceGroup] {
        ShortcutInputCatalog.Category.allCases.compactMap { category -> Self? in
            let choices = ShortcutInputCatalog.entries.filter { $0.category == category }.map(\.shortcut)
            return choices.isEmpty ? nil : Self(title: category.rawValue, choices: choices)
        }
    }

    static func title(for choice: RecordedShortcut) -> String {
        switch choice {
        case let .keyboard(key) where key.keyCode == 0x39 && key.flags == 0:
            return "Caps Lock（切换系统大小写锁定）"
        case let .keyboard(key): return key.label
        case let .media(key): return key.title
        }
    }

    /// Search changes discovery only; it never mutates the selected binding.
    static func filtered(_ groups: [Self], matching query: String) -> [Self] {
        let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !terms.isEmpty else { return groups }
        return groups.compactMap { group in
            let choices = group.choices.filter { choice in
                var fields = [group.title, L10n.key(group.title)]
                switch choice {
                case let .keyboard(key):
                    fields += [key.label, L10n.key(title(for: choice)), String(format: "0x%02X", key.keyCode)]
                    if let modifier = ShortcutRecordingSupport.modifier(for: key.keyCode) { fields.append(modifier.rawValue) }
                case let .media(key):
                    fields += [key.title, L10n.key(key.title), String(format: "0x%04X", key.key.rawValue)]
                }
                return terms.allSatisfy { term in fields.contains { $0.localizedStandardContains(term) } }
            }
            return choices.isEmpty ? nil : Self(title: group.title, choices: choices)
        }
    }
}

struct ShortcutChoicePresentationKey: PreferenceKey {
    static let defaultValue: ShortcutChoicePresentation? = nil

    static func reduce(value: inout ShortcutChoicePresentation?, nextValue: () -> ShortcutChoicePresentation?) {
        value = nextValue() ?? value
    }
}

/// Anchor to the editor’s leading trigger and keep the list within the visible window.
struct ShortcutChoicePresentation: View {
    let trigger: Anchor<CGRect>
    let picker: ShortcutChoicePicker
    @State private var obscuredBottom: CGFloat = 0

    var body: some View {
        GeometryReader { geometry in
            let button = geometry[trigger]
            let gap: CGFloat = 3
            let bottomInset: CGFloat = 8
            let y = button.maxY + gap
            let available = geometry.size.height - obscuredBottom - bottomInset - y
            let height = min(312, max(0, available))

            picker.frame(width: button.width, height: height)
                .background(ShortcutChoiceEventMonitor(close: picker.onClose).allowsHitTesting(false))
                .position(x: button.midX, y: y + height / 2)
        }
        .background(ShortcutChoiceVisibleBottom { obscuredBottom = $0 }.allowsHitTesting(false))
    }
}

private struct ShortcutChoiceVisibleBottom: NSViewRepresentable {
    var update: (CGFloat) -> Void

    func makeNSView(context: Context) -> Probe { Probe() }

    func updateNSView(_ view: Probe, context: Context) {
        view.update = update
        view.scheduleMeasurement()
    }

    final class Probe: NSView {
        var update: ((CGFloat) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self)
            guard let window else { return }
            for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification, NSWindow.didChangeScreenNotification] {
                center.addObserver(self, selector: #selector(scheduleMeasurement), name: name, object: window)
            }
            center.addObserver(self, selector: #selector(scheduleMeasurement),
                               name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
            scheduleMeasurement()
        }

        @objc func scheduleMeasurement() {
            DispatchQueue.main.async { [weak self] in
                guard let self, let window, let screen = window.screen else { return }
                let screenBounds = window.convertToScreen(convert(bounds, to: nil))
                update?(max(0, screen.visibleFrame.minY - screenBounds.minY))
            }
        }
    }
}

struct ShortcutChoicePicker: View {
    let groups: [ShortcutChoiceGroup]
    let selected: RecordedShortcut?
    var onSelect: (RecordedShortcut) -> Void
    var onClose: () -> Void
    @State private var query = ""
    @State private var highlighted: Int?
    @State private var scrollTarget: Int?
    @FocusState private var searchFocused: Bool

    init(groups: [ShortcutChoiceGroup], selected: RecordedShortcut?,
         onSelect: @escaping (RecordedShortcut) -> Void, onClose: @escaping () -> Void) {
        self.groups = groups
        self.selected = selected
        self.onSelect = onSelect
        self.onClose = onClose
        // Give the scroll view its target before it lays out the first visible rows.
        _scrollTarget = State(initialValue: groups.flatMap(\.choices).firstIndex { $0 == selected })
    }

    var body: some View {
        let visibleGroups = ShortcutChoiceGroup.filtered(groups, matching: query)
        let choices = visibleGroups.flatMap(\.choices)
        VStack(spacing: 2) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField(L10n.key("搜索按键"), text: $query).textFieldStyle(.roundedBorder)
                    .accessibilityLabel(L10n.key("搜索按键"))
                    .focused($searchFocused)
                    .onSubmit {
                        if let index = highlighted ?? choices.indices.first, choices.indices.contains(index) {
                            onSelect(choices[index])
                        }
                    }
            }.frame(height: 24)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(visibleGroups.indices, id: \.self) { groupIndex in
                            let group = visibleGroups[groupIndex]
                            let start = visibleGroups.prefix(groupIndex).reduce(0) { $0 + $1.choices.count }
                            Text(L10n.key(group.title)).font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary).padding(.top, 4).padding(.horizontal, 8)
                                .accessibilityAddTraits(.isHeader)
                            ForEach(group.choices.indices, id: \.self) { index in
                                let choice = group.choices[index]
                                let row = start + index
                                Button { onSelect(choice) } label: {
                                    HStack {
                                        Text(L10n.key(ShortcutChoiceGroup.title(for: choice)))
                                        Spacer(minLength: 4)
                                        if choice == selected { Image(systemName: "checkmark").foregroundStyle(Color.accentColor) }
                                    }.padding(.horizontal, 8).frame(minHeight: 28).contentShape(Rectangle())
                                        .background(row == highlighted ? Color.accentColor.opacity(0.20) : .clear,
                                                    in: RoundedRectangle(cornerRadius: 5))
                                }.buttonStyle(.plain).id(row)
                                    .accessibilityAddTraits(choice == selected ? [.isSelected] : [])
                            }
                        }
                    }
                    .scrollTargetLayout()
                    .padding(.horizontal, 2)
                }
                .scrollPosition(id: $scrollTarget, anchor: .center)
                .scrollIndicators(.visible)
                .overlay {
                    if choices.isEmpty {
                        Text(L10n.key("没有匹配的按键")).font(.callout).foregroundStyle(.secondary)
                    }
                }
                .onChange(of: query) { _, _ in
                    highlighted = nil
                    proxy.scrollTo(0, anchor: .top)
                }
                .onChange(of: highlighted) { _, row in
                    if let row { proxy.scrollTo(row) }
                }
            }
        }
        .padding(5)
        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 9))
        .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(.primary.opacity(0.18)).allowsHitTesting(false) }
        .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
        .defaultFocus($searchFocused, true)
        .onAppear { DispatchQueue.main.async { searchFocused = true } }
        .onKeyPress(keys: [.upArrow, .downArrow]) { press in
            guard !choices.isEmpty else { return .handled }
            let offset = press.key == .upArrow ? -1 : 1
            let current = highlighted ?? (offset < 0 ? choices.count : -1)
            highlighted = min(max(current + offset, 0), choices.count - 1)
            return .handled
        }
    }
}


// Consume dismissal events before they reach the binding editor.
private struct ShortcutChoiceEventMonitor: NSViewRepresentable {
    var close: () -> Void

    func makeNSView(context: Context) -> MonitorView { MonitorView() }

    func updateNSView(_ view: MonitorView, context: Context) { view.close = close }

    static func dismantleNSView(_ view: MonitorView, coordinator: ()) { view.stopMonitoring() }

    final class MonitorView: NSView {
        var close: (() -> Void)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopMonitoring()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
                guard let self, let window = self.window, event.window === window else { return event }
                if event.type == .keyDown {
                    guard (window.firstResponder as? NSTextView)?.hasMarkedText() != true else { return event }
                    // Arrow keys navigate the results while the search field keeps focus.
                    if event.keyCode == 0x30 { return nil }
                    guard event.keyCode == 0x35 else { return event }
                } else {
                    let point = event.locationInWindow
                    guard point.x.isFinite, point.y.isFinite,
                          !bounds.contains(convert(point, from: nil)) else { return event }
                }
                close?()
                return nil
            }
        }

        func stopMonitoring() {
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        }
    }
}
