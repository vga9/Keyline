#if DEBUG
import AppKit
import SwiftUI

@MainActor enum WorkspaceFooterSelfTest {
    static func run() -> Bool {
        _ = NSApplication.shared
        let previous = AppLanguage.previewLanguage
        AppLanguage.previewLanguage = .simplifiedChinese
        defer { AppLanguage.previewLanguage = previous }
        let states: [WorkspaceFooterState] = [
            .coreSetup, .permissions, .accessibilityPermission, .inputMonitoringPermission,
            .helperIssue(.notInstalled), .helperIssue(.needsRepair), .helperIssue(.needsUpdate),
            .helperIssue(.approvalRequired),
            .bluetooth, .bluetoothOff, .bluetoothUnsupported, .noRemoteDetected, .disconnected,
            .voiceDisconnected, .voiceNotReady,
            .captureFailed(.notPrivileged), .captureFailed(.notPermitted), .captureFailed(.exclusiveAccess),
            .captureFailed(.helperUnavailable), .captureFailed(.helperApprovalRequired),
            .captureFailed(.helperNotInstalled), .captureFailed(.helperNeedsReinstall),
            .captureFailed(.helperNeedsUpdate),
            .captureFailed(.other(Int32(bitPattern: 0xE00002D7))), .blank,
            .pausedInKeyline, .noMapping, .mappingAvailable, .audioIssue("音频设备尚未就绪")
        ]
        var count = 0, failures = 0
        func check(_ value: @autoclosure () -> Bool, _ label: String) {
            count += 1
            if !value() { failures += 1; FileHandle.standardError.write(Data("[FOOTER-LAYOUT] FAIL \(label)\n".utf8)) }
        }
        func pixels(_ state: WorkspaceFooterState, showsBaseStatus: Bool,
                    activeSettingsDestination: WorkspaceFooterState.Destination? = nil) -> Data? {
            let renderer = ImageRenderer(content: WorkspaceFooterView(
                state: state, showsBaseStatus: showsBaseStatus,
                activeSettingsDestination: activeSettingsDestination, navigate: { _ in }
            ).frame(width: 820))
            return renderer.cgImage?.dataProvider?.data.map { $0 as Data }
        }
        if let hiddenPermission = pixels(.permissions, showsBaseStatus: false),
           let hiddenReady = pixels(.mappingAvailable, showsBaseStatus: false),
           let shownPermission = pixels(.permissions, showsBaseStatus: true),
           let shownReady = pixels(.mappingAvailable, showsBaseStatus: true),
           let suppressedSamePage = pixels(.permissions, showsBaseStatus: true,
                                           activeSettingsDestination: .privacy),
           let otherPageEntry = pixels(.bluetoothOff, showsBaseStatus: true,
                                       activeSettingsDestination: .privacy) {
            check(hiddenPermission == hiddenReady,
                  "compact manager footer mode hides base state")
            let hiddenNotice = ImageRenderer(content: WorkspaceFooterView(
                state: .permissions, showsBaseStatus: false, notice: "已导出方案", navigate: { _ in }
            )).cgImage?.dataProvider?.data.map { $0 as Data }
            check(hiddenNotice != nil && hiddenNotice != hiddenPermission,
                  "compact manager footer mode still renders operation feedback")
            check(shownPermission != shownReady,
                  "visible base footer distinguishes blocker and ready states")
            check(suppressedSamePage != shownPermission,
                  "settings footer suppresses only the current page destination button")
            check(otherPageEntry != nil,
                  "settings footer renders a cross-page destination entry")
        } else {
            check(false, "footer pixel fixture renders")
        }
        func blankReference(height: CGFloat) -> Data? {
            let renderer = ImageRenderer(content: Color.clear.frame(width: 820, height: height))
            return renderer.cgImage?.dataProvider?.data.map { $0 as Data }
        }
        if let visibleBlank = pixels(.blank, showsBaseStatus: true),
           let hiddenBlank = pixels(.blank, showsBaseStatus: false),
           let settingsBlank = pixels(.blank, showsBaseStatus: true,
                                      activeSettingsDestination: .devices),
           let visibleReference = blankReference(height: 46),
           let hiddenReference = blankReference(height: 30),
           let visibleStatus = pixels(.mappingAvailable, showsBaseStatus: true) {
            check(visibleBlank == settingsBlank && visibleBlank == visibleReference &&
                  hiddenBlank == hiddenReference && visibleBlank != visibleStatus,
                  "blank waiting transition renders exactly a clear fixed-height strip with no icon, copy or entry pixels")
        } else {
            check(false, "blank footer pixel fixture renders")
        }
        do {
            let recorder = PrivacyLayoutRecorder()
            let footer = WorkspaceFooterView(
                state: .blank, showsBaseStatus: true,
                activeSettingsDestination: .devices, navigate: { _ in }
            ).environment(\.privacyLayoutRecorder, recorder)
            let host = NSHostingView(rootView: footer)
            host.frame = NSRect(x: 0, y: 0, width: 820, height: 46)
            host.layoutSubtreeIfNeeded()
            let frames = recorder.frames(in: host)
            check(frames["footer.status"] == nil && frames["footer.statusIcon"] == nil &&
                  frames["footer.destination"] == nil && abs(host.fittingSize.height - 46) < 0.5,
                  "blank waiting transition keeps fixed 46pt height without icon, copy or entry")
        }
        do {
            let recorder = PrivacyLayoutRecorder()
            let footer = WorkspaceFooterView(
                state: .helperIssue(.notInstalled), showsBaseStatus: true,
                activeSettingsDestination: .privacy, notice: "已导出方案", navigate: { _ in }
            ).environment(\.privacyLayoutRecorder, recorder)
            let host = NSHostingView(rootView: footer)
            host.frame = NSRect(x: 0, y: 0, width: 820, height: 46)
            host.layoutSubtreeIfNeeded()
            let frames = recorder.frames(in: host)
            check(frames["footer.status"] != nil && frames["footer.notice"] != nil &&
                  frames["footer.destination"] == nil && abs(host.fittingSize.height - 46) < 0.5,
                  "settings footer shows base status and necessary notice without duplicate entry")
        }
        do {
            let recorder = PrivacyLayoutRecorder()
            let footer = WorkspaceFooterView(
                state: .permissions, showsBaseStatus: true,
                activeSettingsDestination: .privacy, operationError: "导入失败", navigate: { _ in }
            ).environment(\.privacyLayoutRecorder, recorder)
            let host = NSHostingView(rootView: footer)
            host.frame = NSRect(x: 0, y: 0, width: 820, height: 46)
            host.layoutSubtreeIfNeeded()
            let frames = recorder.frames(in: host)
            check(frames["footer.status"] != nil && frames["footer.operationError"] != nil &&
                  frames["footer.destination"] == nil && abs(host.fittingSize.height - 46) < 0.5,
                  "settings footer shows base status and necessary error without duplicate entry")
        }
        let compactHost = NSHostingView(rootView: WorkspaceFooterView(
            state: .permissions, showsBaseStatus: false, navigate: { _ in }
        ))
        compactHost.frame = NSRect(x: 0, y: 0, width: 820, height: 30)
        compactHost.layoutSubtreeIfNeeded()
        check(abs(compactHost.fittingSize.height - 30) < 0.5,
              "compact manager footer keeps its 30pt feedback strip")
        do {
            let actions = NavigationActions()
            var navigated: [WorkspaceFooterState.Destination] = []
            let footer = WorkspaceFooterView(
                state: .permissions, showsBaseStatus: true,
                activeSettingsDestination: .privacy, navigate: { navigated.append($0) }
            ).environment(\.navigationActions, actions)
            let host = NSHostingView(rootView: footer)
            let bounds = NSRect(x: 0, y: 0, width: 820, height: 46)
            let window = NSWindow(contentRect: bounds,
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            host.frame = bounds
            defer { window.contentView = nil; window.close() }
            RunLoop.main.run(until: Date().addingTimeInterval(0.25))
            host.layoutSubtreeIfNeeded()
            check(actions.buttons["footer.destination.privacy"] == nil &&
                  actions.buttons["footer.destination.devices"] == nil,
                  "settings footer omits the entry for the current Privacy page")
        }
        do {
            let actions = NavigationActions()
            var navigated: [WorkspaceFooterState.Destination] = []
            let footer = WorkspaceFooterView(
                state: .bluetoothOff, showsBaseStatus: true,
                activeSettingsDestination: .privacy, navigate: { navigated.append($0) }
            ).environment(\.navigationActions, actions)
            let host = NSHostingView(rootView: footer)
            let bounds = NSRect(x: 0, y: 0, width: 820, height: 46)
            let window = NSWindow(contentRect: bounds,
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            host.frame = bounds
            defer { window.contentView = nil; window.close() }
            RunLoop.main.run(until: Date().addingTimeInterval(0.25))
            host.layoutSubtreeIfNeeded()
            check(actions.buttons["footer.destination.privacy"] == nil &&
                  actions.buttons["footer.destination.devices"] != nil,
                  "settings footer keeps the entry for another settings page")
            actions.buttons["footer.destination.devices"]?()
            check(navigated == [.devices], "settings footer cross-page entry routes to Devices & Audio")
        }
        let recovery = "撤销导入"
        let imported = WorkspaceFooterView(state: .permissions, notice: "已导入，方案未启用",
                                          recoveryTitle: recovery, navigate: { _ in })
        let applicationImport = WorkspaceFooterView(state: .permissions, notice: "已导入，方案未启用", navigate: { _ in })
        let expired = WorkspaceFooterView(state: .permissions, recoveryTitle: recovery, navigate: { _ in })
        let failed = WorkspaceFooterView(state: .permissions, notice: "已导入，方案未启用",
                                         operationError: "导入失败", recoveryTitle: recovery, navigate: { _ in })
        let enabledScheme = RemoteScheme(id: UUID(), name: String(repeating: "已有方案", count: 20),
                                         scope: .application(bundleIdentifier: "example.app", name: "Example"),
                                         enabled: true, preset: nil, bindings: [:])
        let conflict = WorkspaceFooterView(state: .permissions, notice: "已导入，方案未启用",
                                           enableConflict: enabledScheme, recoveryTitle: recovery, navigate: { _ in })
        check(imported.recoveryTitle == recovery, "permission notice can coexist with an import receipt and its recovery")
        check(applicationImport.recoveryTitle == nil, "an added application scheme needs only a receipt")
        check(expired.recoveryTitle == recovery, "expired receipt leaves its recovery button available")
        check(failed.recoveryTitle == recovery, "a failed operation keeps the last valid recovery action")
        check(conflict.recoveryTitle == recovery, "application conflict does not hide a valid recovery action")
        for footer in [imported, applicationImport, expired, failed, conflict] {
            let host = NSHostingView(rootView: footer)
            host.frame = NSRect(x: 0, y: 0, width: 820, height: 46)
            host.layoutSubtreeIfNeeded()
            check(abs(host.fittingSize.height - 46) < 0.5, "permission and operation feedback fit one fixed-height footer")
        }
        func intrinsicWidth(_ title: String, emphasized: Bool) -> CGFloat {
            let text = Text(title).font(.system(size: 12))
                .fontWeight(emphasized ? .medium : .regular)
                .lineLimit(1).fixedSize(horizontal: true, vertical: false)
            return NSHostingView(rootView: text).fittingSize.width
        }
        for language in [AppLanguage.simplifiedChinese, .traditionalChinese, .english] {
            AppLanguage.previewLanguage = language
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                for width in [820.0, 1000.0] {
                    for state in states {
                        let host = NSHostingView(rootView: WorkspaceFooterView(state: state, notice: "已导出方案", navigate: { _ in }))
                        host.appearance = NSAppearance(named: appearance)
                        host.frame = NSRect(x: 0, y: 0, width: width, height: 46)
                        host.layoutSubtreeIfNeeded()
                        check(abs(host.fittingSize.height - 46) < 0.5, "all real states keep a fixed footer height")
                    }
                }
                for width in [820.0, 700.0, 580.0] {
                    for state in states {
                        let recorder = PrivacyLayoutRecorder()
                        let host = NSHostingView(rootView: WorkspaceFooterView(
                            state: state, navigate: { _ in }
                        ).environment(\.privacyLayoutRecorder, recorder))
                        host.appearance = NSAppearance(named: appearance)
                        host.frame = NSRect(x: 0, y: 0, width: width, height: 46)
                        host.layoutSubtreeIfNeeded()
                        let frames = recorder.frames(in: host)
                        let fullWidth = state.isBlank ? 0 : intrinsicWidth(state.localizedTitle, emphasized: state.emphasized)
                        check(abs(host.fittingSize.height - 46) < 0.5,
                              "\(language.rawValue) footer keeps fixed height at \(width) for \(state.title)")
                        if state.isBlank {
                            check(frames["footer.status"] == nil && frames["footer.statusIcon"] == nil &&
                                  frames["footer.destination"] == nil && state.destination == nil,
                                  "\(language.rawValue) blank transition footer renders no status, icon or entry at \(width)")
                        } else if let status = frames["footer.status"] {
                            check(status.minX >= 0 && status.maxX <= width + 0.5 &&
                                  status.width >= fullWidth * 0.79 - 0.5 &&
                                  status.height > 0,
                                  "\(language.rawValue) footer status is readable without truncation at \(width): \(state.title)")
                            if state.destination != nil {
                                if let destination = frames["footer.destination"] {
                                    check(destination.maxX <= width + 0.5 &&
                                          destination.minX >= status.maxX - 0.5,
                                          "\(language.rawValue) footer destination fits beside status at \(width): \(state.title)")
                                } else {
                                    check(false, "\(language.rawValue) footer destination missing at \(width): \(state.title)")
                                }
                            }
                        } else {
                            check(false, "\(language.rawValue) footer status missing at \(width): \(state.title)")
                        }
                    }
                }
                if let directory = ProcessInfo.processInfo.environment["KEYLINE_FOOTER_CAPTURE_DIR"] {
                    do {
                        guard directory.hasPrefix("/") else { throw CocoaError(.fileWriteInvalidFileName) }
                        let root = VStack(spacing: 0) {
                            ForEach(states.indices, id: \.self) { index in
                                WorkspaceFooterView(state: states[index], navigate: { _ in })
                                if index < states.count - 1 { Divider() }
                            }
                        }.background(Color(nsColor: .windowBackgroundColor))
                        let host = NSHostingView(rootView: root)
                        host.appearance = NSAppearance(named: appearance)
                        host.frame = NSRect(x: 0, y: 0, width: 820, height: states.count * 46 + states.count - 1)
                        host.layoutSubtreeIfNeeded()
                        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw CocoaError(.fileWriteUnknown) }
                        host.cacheDisplay(in: host.bounds, to: bitmap)
                        guard let png = bitmap.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
                        let name = "footer-\(language.rawValue)-\(appearance == .aqua ? "light" : "dark").png"
                        try png.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name), options: .withoutOverwriting)
                    } catch {
                        check(false, "explicit footer snapshot output failed: \(error)")
                    }
                }
            }
        }
        FileHandle.standardOutput.write(Data("[FOOTER-LAYOUT] \(count-failures)/\(count); native SwiftUI light/dark fixed-height layout, not physical acceptance\n".utf8))
        return failures == 0
    }
}
#endif
