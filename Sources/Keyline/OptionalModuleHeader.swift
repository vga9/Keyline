import SwiftUI
#if DEBUG
import AppKit
#endif

/// Shared presentation only; each optional module owns its actions and lifecycle.
struct OptionalModuleHeader: View {
    let symbol: String
    let title: String
    let status: String
    let tint: Color
    var busy = false
    let actionTitle: String
    var actionDisabled = false
    let action: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 21, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .frame(width: 36, height: 36)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text(L10n.key(title)).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                HStack(alignment: .top, spacing: 6) {
                    Circle().fill(tint).frame(width: 6, height: 6).padding(.top, 5)
                        .accessibilityHidden(true)
                    Text(L10n.key(status)).font(.system(size: 12)).foregroundStyle(.secondary)
                        .lineLimit(2).frame(maxWidth: .infinity, alignment: .topLeading)
                        .help(L10n.key(status))
                }.frame(height: 34, alignment: .top)
            }.frame(maxWidth: .infinity, alignment: .leading)
            ZStack {
                Button(action: action) {
                    Text(L10n.key(actionTitle)).lineLimit(1).minimumScaleFactor(0.75)
                        .frame(maxWidth: .infinity)
                }.disabled(actionDisabled)
                if busy {
                    ProgressView().controlSize(.mini).offset(x: -65).accessibilityHidden(true)
                }
            }.frame(width: 112)
        }
        .font(.system(size: 13))
        .padding(.horizontal, 20)
        .frame(height: 94)
    }
}

#if DEBUG
extension OptionalModuleHeader {
    @MainActor static func layoutSelfTest() -> Bool {
        var failures = 0
        for width in [CGFloat(480), 640, 800] {
            for (symbol, title) in [("mic", "遥控器音频"), ("cursorarrow", "鼠标转换")] {
                for busy in [false, true] {
                    for status in ["转换已启用", "已安装但系统未加载驱动；必要时重新启动 Mac"] {
                        let header = OptionalModuleHeader(symbol: symbol, title: title, status: status,
                                                          tint: .green, busy: busy,
                                                          actionTitle: "检查安装结果", action: {})
                        let host = NSHostingView(rootView: header)
                        host.frame = NSRect(x: 0, y: 0, width: width, height: 94)
                        host.layoutSubtreeIfNeeded()
                        if abs(host.fittingSize.height - 94) > 0.5 { failures += 1 }
                    }
                }
            }
        }
        if let directory = ProcessInfo.processInfo.environment["KEYLINE_POINTER_PREVIEW_DIR"] {
            let preview = VStack(spacing: 20) {
                OptionalModuleHeader(symbol: "mic", title: "遥控器音频",
                                     status: "已安装但系统未加载驱动；必要时重新启动 Mac", tint: .secondary,
                                     actionTitle: "重新检查", action: {})
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
                OptionalModuleHeader(symbol: "cursorarrow", title: "鼠标转换", status: "转换已启用", tint: .green,
                                     actionTitle: "停用转换", action: {})
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
            }.padding(20).background(Color(nsColor: .windowBackgroundColor))
            let host = NSHostingView(rootView: preview)
            host.frame = NSRect(x: 0, y: 0, width: 640, height: 248)
            host.layoutSubtreeIfNeeded()
            if let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: bitmap)
                if let data = bitmap.representation(using: .png, properties: [:]) {
                    do { try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent("shared-headers.png")) }
                    catch { failures += 1 }
                } else { failures += 1 }
            } else { failures += 1 }
        }
        FileHandle.standardOutput.write(Data("[OPTIONAL-HEADER] 24 layout cases failures=\(failures)\n".utf8))
        return failures == 0
    }
}
#endif
