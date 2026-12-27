#if DEBUG
import AVFoundation
import Foundation

/// Same setup entrypoints as the settings card; only effects are replaced.
enum AudioDriverSetupSelfTest {
    @MainActor static func run() async -> Bool {
        var count = 0, failures = 0
        func check(_ condition: Bool, _ description: String) {
            count += 1
            if !condition { failures += 1; FileHandle.standardError.write(Data("[AUDIO-SETUP] FAIL: \(description)\n".utf8)) }
        }
        var microphoneAllowed = false, authorizationRequests = 0, permissionEnables = 0
        let permissionFlow = AudioDriverSetup(authorizeMicrophone: {
            authorizationRequests += 1
            return microphoneAllowed
        }, inspect: { .compatible(42) }, prepare: { throw AudioDriverInstaller.Failure.download }, open: { _ in 0 })
        check(authorizationRequests == 0, "constructing setup does not request microphone")
        await permissionFlow.check()?.value
        check(authorizationRequests == 0, "passive driver check does not request microphone")
        await permissionFlow.check(enable: { _ in permissionEnables += 1 })?.value
        check(authorizationRequests == 1 && permissionEnables == 0 && permissionFlow.microphonePermissionRequired,
              "explicit enable requests microphone and denial prevents enabling")
        microphoneAllowed = true
        await permissionFlow.check(enable: { _ in permissionEnables += 1 })?.value
        check(authorizationRequests == 2 && permissionEnables == 1 && !permissionFlow.microphonePermissionRequired,
              "allowing microphone resumes the same enable operation")
        var releasePermission: CheckedContinuation<Bool, Never>?
        let cancelledFlow = AudioDriverSetup(authorizeMicrophone: {
            await withCheckedContinuation { releasePermission = $0 }
        }, inspect: { .compatible(42) }, prepare: { throw AudioDriverInstaller.Failure.download }, open: { _ in 0 })
        let pendingPermission = cancelledFlow.check(enable: { _ in permissionEnables += 100 })
        for _ in 0..<100 where releasePermission == nil { await Task.yield() }
        check(releasePermission != nil, "permission dialog is pending before cancel")
        cancelledFlow.cancel()
        releasePermission?.resume(returning: true)
        await pendingPermission?.value
        check(permissionEnables == 1, "permission completion after cancel never enables audio")
        var systemRequests = 0
        for (status, expected) in [(AVAuthorizationStatus.authorized, true), (.denied, false), (.restricted, false), (.notDetermined, true)] {
            let result = await AudioMicrophonePermission.authorize(status: status, request: { systemRequests += 1; return true })
            check(result == expected, "production permission status dispatch \(status.rawValue)")
        }
        check(systemRequests == 1, "only undetermined status requests system permission")
        for removed in [false, true] {
            var arrived: CheckedContinuation<Void, Never>?
            var answer: CheckedContinuation<Bool, Never>?
            var ready = AudioDriverReadiness.compatible(42), deliveries = 0
            let suspended = AudioDriverSetup(authorizeMicrophone: {
                await withCheckedContinuation { answer = $0; arrived?.resume(); arrived = nil }
            }, inspect: { ready }, prepare: { throw AudioDriverInstaller.Failure.download }, open: { _ in 0 })
            let operation = suspended.check(enable: { _ in deliveries += 1 })
            await withCheckedContinuation { arrived = $0 }
            check(suspended.check(enable: { _ in deliveries += 100 }) == nil, "pending permission cannot duplicate enable")
            if removed { ready = .missing }
            answer?.resume(returning: true)
            await operation?.value
            check(deliveries == (removed ? 0 : 1), "same pending enable continues only with a still-present driver")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("keyline-driver-test-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let package = directory.appendingPathComponent(AudioDriverInstaller.filename)
        do {
            _ = try await AudioDriverInstaller.prepare(directory: directory, fetch: { Data(repeating: 0, count: 103_021) })
            check(false, "same-size forged package must not stage")
        } catch {
            check((error as? AudioDriverInstaller.Failure) == .integrity && !FileManager.default.fileExists(atPath: package.path), "reject forged bytes before staging")
        }

        var probes = 0, downloads = 0, opened = 0, cleaned = 0
        var installerLaunchFails = false
        var enabled: [UInt32] = []
        var readiness = AudioDriverReadiness.missing
        var failure: AudioDriverInstaller.Failure? = .download
        let flow = AudioDriverSetup(authorizeMicrophone: { true }, inspect: { probes += 1; return readiness }, prepare: {
            downloads += 1
            if let failure { throw failure }
            return package
        }, open: { url in
            if installerLaunchFails { throw AudioDriverInstaller.Failure.open }
            if url == package { opened += 1 }
            return 9042
        }, cleanup: { cleaned += 1 }, isInstallerRunning: { $0 == 9042 })
        let enable: (UInt32) -> Void = { enabled.append($0) }
        check(probes == 0 && flow.install() == nil, "idle performs no detection or download")
        await flow.check(enable: enable)?.value
        check(probes == 1 && downloads == 0 && flow.phase == .missing && enabled.isEmpty, "check without driver never installs or enables")
        await flow.install()?.value
        check(flow.error == .download && flow.phase == .missing && opened == 0, "download failure stays retryable")
        failure = .integrity
        await flow.install()?.value
        check(flow.error == .integrity && opened == 0, "failed integrity never opens Installer")
        failure = nil
        installerLaunchFails = true
        await flow.install()?.value
        check(flow.error == .open && flow.phase == .missing && enabled.isEmpty, "Installer launch failure is not readiness")
        installerLaunchFails = false
        await flow.install()?.value
        check(flow.phase == .waiting && opened == 1 && enabled.isEmpty, "opening Installer does not enable audio")
        let beforeReturn = probes
        await flow.installerReturned()?.value
        await flow.installerReturned()?.value
        await flow.installerReturned()?.value
        check(probes == beforeReturn + 1 && flow.phase == .waiting && enabled.isEmpty,
              "at most one automatic probe per Installer launch across frontmost changes")
        await flow.check(enable: enable)?.value
        check(probes == beforeReturn + 2 && flow.phase == .missing && enabled.isEmpty,
              "a manual recheck after a cancelled package window restores Install even while Installer is running")
        await flow.check(installIfMissing: true, enable: enable)?.value
        check(flow.phase == .waiting && opened == 2 && enabled.isEmpty, "an explicit retry can reopen the package in the same Installer")
        readiness = .installedNotLoaded
        check(flow.installerExited(pid: 9001) == nil && cleaned == 0, "unrelated Installer exit is ignored")
        await flow.installerExited(pid: 9042)?.value
        check(cleaned == 1 && flow.phase == .notLoaded && enabled.isEmpty, "Installer exit with unloaded driver is not success")
        readiness = .incompatible
        await flow.check(enable: enable)?.value
        check(flow.phase == .incompatible && enabled.isEmpty, "incompatible is actionable and does not enable")
        readiness = .compatible(31)
        await flow.check(enable: enable)?.value
        check(enabled == [31] && flow.phase == .idle, "verified compatible endpoint enables exactly once")

        for installerStillRunning in [true, false] {
            var explicitEnables: [UInt32] = []
            let installedOnly = AudioDriverSetup(authorizeMicrophone: { true }, inspect: { readiness }, prepare: { package }, open: { _ in 9044 },
                                                 isInstallerRunning: { _ in installerStillRunning })
            readiness = .missing
            let recordEnable: (UInt32) -> Void = { explicitEnables.append($0) }
            await installedOnly.check(installIfMissing: true, enable: recordEnable)?.value
            readiness = .compatible(44)
            if installerStillRunning { await installedOnly.installerReturned()?.value }
            else { await installedOnly.installerExited(pid: 9044)?.value }
            check(installedOnly.phase == .idle && installedOnly.readiness == .compatible(44) && explicitEnables.isEmpty,
                  "installer callback reports readiness without enabling (running: \(installerStillRunning))")
            await installedOnly.check(enable: recordEnable)?.value
            check(explicitEnables == [44], "only explicit enable connects the compatible endpoint")
        }

        readiness = .missing
        let manualInstall = AudioDriverSetup(authorizeMicrophone: { true }, inspect: { readiness }, prepare: { package }, open: { _ in 9049 })
        await manualInstall.check(installIfMissing: true)?.value
        readiness = .compatible(49)
        await manualInstall.check()?.value
        check(manualInstall.phase == .idle && manualInstall.readiness == .compatible(49),
              "manual Check Installation also returns to the explicit Enable action")

        let abandoned = AudioDriverSetup(authorizeMicrophone: { true }, inspect: { readiness }, prepare: { package }, open: { _ in 9043 },
                                         isInstallerRunning: { _ in true })
        readiness = .missing
        await abandoned.check(enable: enable)?.value
        await abandoned.install()?.value
        check(abandoned.phase == .waiting, "opening Installer preserves a pending return check")
        abandoned.cancel()
        readiness = .compatible(51)
        await abandoned.installerReturned()?.value
        await abandoned.installerExited(pid: 9043)?.value
        check(abandoned.phase == .idle && enabled == [31], "cancelled install never enables on late return or process exit")

        var entered: CheckedContinuation<Void, Never>?
        var release: CheckedContinuation<AudioDriverReadiness, Never>?
        let slow = AudioDriverSetup(authorizeMicrophone: { true }, inspect: {
            await withCheckedContinuation { continuation in
                release = continuation
                entered?.resume(); entered = nil
            }
        }, prepare: { package }, open: { _ in opened += 1; return 9042 })
        let pending = slow.check(enable: enable)
        await withCheckedContinuation { entered = $0 }
        check(slow.check(enable: enable) == nil, "in-flight setup cannot be reentered")
        slow.cancel()
        release?.resume(returning: .compatible(77)); release = nil
        await pending?.value
        check(slow.phase == .idle && enabled == [31], "late probe after cancel never enables")

        var waiting: CheckedContinuation<URL, Never>?
        let lateInstaller = AudioDriverSetup(authorizeMicrophone: { true }, inspect: { .missing }, prepare: {
            await withCheckedContinuation { continuation in
                waiting = continuation
                entered?.resume(); entered = nil
            }
        }, open: { _ in opened += 1; return 9042 })
        await lateInstaller.check(enable: enable)?.value
        let download = lateInstaller.install()
        await withCheckedContinuation { entered = $0 }
        lateInstaller.cancel()
        waiting?.resume(returning: package); waiting = nil
        await download?.value
        check(lateInstaller.phase == .idle && opened == 2, "late download after cancel never opens Installer")

        // A stale Install button cannot download over a ready or unloaded dependency.
        var recoveryDownloads = 0, recoveryEnables = 0
        let recovery = AudioDriverSetup(authorizeMicrophone: { true }, inspect: { readiness }, prepare: { recoveryDownloads += 1; return package }, open: { _ in 9050 })
        readiness = .installedNotLoaded
        await recovery.check(installIfMissing: true) { _ in recoveryEnables += 1 }?.value
        check(recovery.phase == .notLoaded && recoveryDownloads == 0 && recoveryEnables == 0, "an unloaded driver needs a recheck, not a second download")
        readiness = .compatible(42)
        await recovery.check(installIfMissing: true) { _ in recoveryEnables += 1 }?.value
        check(recovery.phase == .idle && recoveryDownloads == 0 && recoveryEnables == 0, "a stale install click neither downloads nor silently enables")
        readiness = .missing
        await recovery.check(installIfMissing: true) { _ in recoveryEnables += 1 }?.value
        check(recovery.phase == .waiting && recoveryDownloads == 1 && recoveryEnables == 0, "missing driver returns to explicit installer path, not readiness")

        let passive = AudioDriverSetup(authorizeMicrophone: { true }, inspect: { .missing }, prepare: { recoveryDownloads += 1; return package }, open: { _ in 9051 })
        passive.observe(.compatible(42))
        passive.observe(.missing)
        check(passive.readiness == .missing && passive.phase == .idle && recoveryDownloads == 1 && recoveryEnables == 0,
              "a passive device removal refreshes installation guidance without opening the Installer")

        let pointerRetrySucceeded = await PointerHostPreparation.cancellationSelfTest()
        check(pointerRetrySucceeded, "pointer cancellation restores Install; late completion cannot reveal Finder or replace retry")

        check(OptionalDependencyInstallRows.isExpanded(dependencyAvailable: false, override: nil) &&
              !OptionalDependencyInstallRows.isExpanded(dependencyAvailable: true, override: nil) &&
              !OptionalDependencyInstallRows.isExpanded(dependencyAvailable: false, override: false) &&
              OptionalDependencyInstallRows.isExpanded(dependencyAvailable: true, override: true),
              "manual installation follows dependency defaults and honours the user's toggle")

        let profile = LoopbackDriverProfile.current
        func device(_ uid: String, rate: Double = 48_000) -> AudioDeviceDescriptor {
            .init(id: 42, uid: uid, name: profile.deviceName, inputChannels: 2, outputChannels: 2, nominalSampleRate: rate, transport: 0)
        }
        check(AudioDriverReadiness.resolve(devices: [device("same-name-other-uid")], installed: false) == .missing, "name alone must not pass")
        check(AudioDriverReadiness.resolve(devices: [device(profile.deviceUID, rate: 44_100)], installed: true) == .incompatible, "wrong sample rate is not ready")
        check(AudioDriverReadiness.resolve(devices: [device(profile.deviceUID), device(profile.deviceUID)], installed: true) == .incompatible, "ambiguous identity is not ready")
        check(AudioDriverReadiness.resolve(devices: [device(profile.deviceUID)], installed: false) == .compatible(42), "real HAL endpoint is sufficient, without installation receipt")
        FileHandle.standardOutput.write(Data("[AUDIO-SETUP] \(count - failures)/\(count) passed; no network, Installer, real HAL, preferences or permission changes\n".utf8))
        return failures == 0
    }
}
#endif
