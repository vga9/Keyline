import AppKit
import SwiftUI

/// Read-only installation information. Keyline never runs the copied command.
struct OptionalDependencyLink: View {
    enum Dependency: String {
        case blackHole = "https://github.com/ExistentialAudio/BlackHole"
        case blackHoleHomebrew = "brew install --cask blackhole-2ch"
        case hammerspoonHomebrew = "brew install --cask hammerspoon"
        case hammerspoon = "https://github.com/Hammerspoon/hammerspoon/releases"

        var title: String {
            switch self {
            case .blackHole, .hammerspoon: "官方 GitHub 地址"
            case .blackHoleHomebrew, .hammerspoonHomebrew: "Homebrew"
            }
        }

        var copyLabel: String { isCommand ? "复制命令" : "复制 GitHub 地址" }
        private var isCommand: Bool { self == .blackHoleHomebrew || self == .hammerspoonHomebrew }
        var symbol: String { isCommand ? "terminal" : "link" }
    }
    let dependency: Dependency
    private let didCopy: () -> Void
    @State private var copied = false
    init(_ dependency: Dependency, didCopy: @escaping () -> Void = {}) {
        self.dependency = dependency
        self.didCopy = didCopy
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: dependency.symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 28, height: 28)
                .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 7))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(L10n.key(dependency.title))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(verbatim: dependency.rawValue)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                NSPasteboard.general.clearContents()
                copied = NSPasteboard.general.setString(dependency.rawValue, forType: .string)
                if copied { didCopy() }
            } label: {
                Label(L10n.key(copied ? "已复制" : dependency.copyLabel),
                      systemImage: copied ? "checkmark" : "doc.on.doc")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .fixedSize()
        }
        .padding(10)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(.secondary.opacity(0.2)))
    }
}

/// Identical installation rows for the two independent optional modules.
struct OptionalDependencyInstallRows: View {
    let github: OptionalDependencyLink.Dependency
    let homebrew: OptionalDependencyLink.Dependency
    /// `nil` is an unread dependency, not a confirmed missing installation.
    var dependencyAvailable: Bool?
    var didCopy: () -> Void = {}
    @State private var expandedOverride: Bool?

    private var expanded: Bool { Self.isExpanded(dependencyAvailable: dependencyAvailable, override: expandedOverride) }

    static func isExpanded(dependencyAvailable: Bool?, override: Bool?) -> Bool {
        override ?? (dependencyAvailable == false)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                expandedOverride = !expanded
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold)).frame(width: 12).accessibilityHidden(true)
                    Text(L10n.key("手动安装"))
                    Spacer(minLength: 0)
                }.padding(.vertical, 4).contentShape(Rectangle())
            }.buttonStyle(.plain)
                .accessibilityValue(L10n.key(expanded ? "已展开" : "已折叠"))
            if expanded {
                OptionalDependencyLink(github, didCopy: didCopy)
                OptionalDependencyLink(homebrew, didCopy: didCopy)
            }
        }.font(.caption).foregroundStyle(.secondary)
            .onChange(of: dependencyAvailable) { _, _ in expandedOverride = nil }
    }
}
