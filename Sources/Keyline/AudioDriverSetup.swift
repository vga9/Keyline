import AVFoundation
import AppKit
import CoreAudio
import CryptoKit
import SwiftUI

/// Only this fixed, vendor-signed package can be handed to macOS Installer.
struct AudioDriverInstaller {
    static let filename = "BlackHole2ch-0.7.1.pkg"
    static let source = URL(string: "https://existential.audio/downloads/\(filename)")!
    private static let size = 103_021
    private static let digest = "57b540f27a3e29c37e310e01bee0fdfab76733087e47f997ef9dccf851400dcf"
    enum Failure: Error, Equatable { case download, integrity, staging, open }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    }

    static func prepare(directory: URL, fetch: @Sendable () async throws -> Data = download) async throws -> URL {
        let data: Data
        do { data = try await fetch() }
        catch { try Task.checkCancellation(); throw error }
        try Task.checkCancellation()
        guard data.count == size, SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == digest else { throw Failure.integrity }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let destination = directory.appendingPathComponent(filename)
            try data.write(to: destination, options: .atomic)
            return destination
        } catch { throw Failure.staging }
    }

    private static let download: @Sendable () async throws -> Data = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 60
        let session = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(from: source)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == source,
              response.expectedContentLength <= Int64(size) else { throw Failure.download }
        var data = Data(capacity: size)
        for try await byte in bytes {
            guard data.count < size else { throw Failure.integrity }
            data.append(byte)
        }
        return data
    }

    @MainActor static func open(_ package: URL) async throws -> pid_t {
        let installer = URL(fileURLWithPath: "/System/Library/CoreServices/Installer.app", isDirectory: true)
        guard Bundle(url: installer)?.bundleIdentifier == "com.apple.installer" else { throw Failure.open }
        try Task.checkCancellation()
        do {
            let app = try await NSWorkspace.shared.open([package], withApplicationAt: installer, configuration: NSWorkspace.OpenConfiguration())
            return app.processIdentifier
        }
        catch { throw Failure.open }
    }
}

enum AudioDriverReadiness: Equatable, Sendable {
    case missing, installedNotLoaded, incompatible, compatible(AudioDeviceID)

    static func resolve(devices: [AudioDeviceDescriptor], installed: Bool) -> Self {
        let profile = LoopbackDriverProfile.current
        if let usable = profile.endpoint(in: devices) { return .compatible(usable.id) }
        if devices.contains(where: { $0.uid == profile.deviceUID }) { return .incompatible }
        return installed ? .installedNotLoaded : .missing
    }

    static var installedOnDisk: Bool {
        FileManager.default.fileExists(atPath: "/Library/Audio/Plug-Ins/HAL/BlackHole2ch.driver/Contents/Info.plist")
    }

    static func inspect() async -> Self {
        await Task.detached(priority: .utility) {
            let devices = CoreAudioDeviceCatalog.devices(matchingUID: LoopbackDriverProfile.current.deviceUID)
            return resolve(devices: devices, installed: installedOnDisk)
        }.value
    }
}

/// Scoped to the open settings card. Leaving or cancelling disarms late callbacks.
@MainActor final class AudioDriverSetup: ObservableObject {
    enum Phase: Equatable { case idle, checking, missing, downloading, waiting, notLoaded, incompatible }
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var readiness: AudioDriverReadiness?
    @Published private(set) var error: AudioDriverInstaller.Failure?
    private var task: Task<Void, Never>?
    private var generation = 0
    private var installerPID: pid_t?
    private var canCheckOnReturn = false

    @Published private(set) var microphonePermissionRequired = false
    private let authorizeMicrophone: () async -> Bool
    private let inspect: () async -> AudioDriverReadiness
    private let prepare: () async throws -> URL
    private let open: (URL) async throws -> pid_t
    private let cleanup: () -> Void
    private let isInstallerRunning: (pid_t) -> Bool

    init(authorizeMicrophone: @escaping () async -> Bool,
         inspect: @escaping () async -> AudioDriverReadiness,
         prepare: @escaping () async throws -> URL, open: @escaping (URL) async throws -> pid_t,
         cleanup: @escaping () -> Void = {},
         isInstallerRunning: @escaping (pid_t) -> Bool = { NSRunningApplication(processIdentifier: $0)?.isTerminated == false }) {
        self.authorizeMicrophone = authorizeMicrophone
        self.inspect = inspect; self.prepare = prepare; self.open = open; self.cleanup = cleanup; self.isInstallerRunning = isInstallerRunning
    }

    convenience init() {
        let directory = AppStorage.applicationSupportDirectory.appendingPathComponent("DriverSetup", isDirectory: true)
        self.init(authorizeMicrophone: { await AudioMicrophonePermission.authorize() }, inspect: AudioDriverReadiness.inspect, prepare: { try await AudioDriverInstaller.prepare(directory: directory) },
                  open: AudioDriverInstaller.open,
                  cleanup: { try? FileManager.default.removeItem(at: directory.appendingPathComponent(AudioDriverInstaller.filename)) })
    }

    /// Settings already observes HAL changes. Adopt new evidence without enabling or installing.
    func observe(_ result: AudioDriverReadiness) {
        guard result != readiness else { return }
        readiness = result
        if task == nil, installerPID == nil, [.missing, .notLoaded, .incompatible].contains(phase) {
            phase = .idle; error = nil
        }
    }

    @discardableResult func check(installIfMissing: Bool = false, keepWaitingForInstaller: Bool = false, enable: ((AudioDeviceID) -> Void)? = nil) -> Task<Void, Never>? {
        guard task == nil else { return nil }
        let afterInstaller = phase == .waiting
        error = nil; phase = .checking
        generation += 1
        let request = generation
        let inspect = inspect
        let work = Task { [weak self] in
            let result = await inspect()
            guard let self, !Task.isCancelled, generation == request else { return }
            if readiness != result { readiness = result }
            if case .compatible = result, !installIfMissing, enable != nil {
                let allowed = await authorizeMicrophone()
                guard !Task.isCancelled, generation == request else { return }
                microphonePermissionRequired = !allowed
                guard allowed else { task = nil; phase = .idle; return }
                // A driver may disappear while the system permission dialog is open.
                let current = await inspect()
                guard !Task.isCancelled, generation == request else { return }
                guard current == result else {
                    task = nil; readiness = current; phase = .idle
                    return
                }
            }
            task = nil
            switch result {
            case .missing:
                // Installer may stay open after cancelling its package window. An explicit
                // recheck with no endpoint restores the user's Install button.
                phase = keepWaitingForInstaller && afterInstaller && installerPID != nil ? .waiting : .missing
                if installIfMissing && phase == .missing { await install()?.value }
            case .installedNotLoaded: phase = .notLoaded
            case .incompatible: phase = .incompatible
            case .compatible(let id):
                phase = .idle
                if !installIfMissing { enable?(id) }
            }
        }
        task = work
        return work
    }

    @discardableResult func install() -> Task<Void, Never>? {
        guard phase == .missing, task == nil else { return nil }
        error = nil; phase = .downloading
        generation += 1
        let request = generation
        let prepare = prepare, open = open
        let work = Task { [weak self] in
            do {
                let package = try await prepare()
                guard let self, !Task.isCancelled, generation == request else { return }
                let pid = try await open(package)
                guard !Task.isCancelled, generation == request else { return }
                installerPID = pid
                canCheckOnReturn = true
                task = nil; phase = .waiting
            } catch {
                guard let self, !Task.isCancelled, generation == request else { return }
                task = nil; phase = .missing
                self.error = (error as? AudioDriverInstaller.Failure) ?? .download
            }
        }
        task = work
        return work
    }

    func cancel() {
        generation += 1
        task?.cancel(); task = nil; error = nil; phase = .idle; installerPID = nil; canCheckOnReturn = false
    }

    @discardableResult func installerReturned() -> Task<Void, Never>? {
        guard canCheckOnReturn, [.waiting, .notLoaded, .incompatible].contains(phase), let pid = installerPID else { return nil }
        canCheckOnReturn = false
        return isInstallerRunning(pid) ? check(keepWaitingForInstaller: true) : installerExited(pid: pid)
    }

    @discardableResult func installerExited(pid: pid_t) -> Task<Void, Never>? {
        guard installerPID == pid else { return nil }
        installerPID = nil
        canCheckOnReturn = false
        cleanup()
        return [.waiting, .notLoaded, .incompatible].contains(phase) ? check() : nil
    }
}

/// Requests permission only for an explicit audio enable operation; no capture session.
@MainActor enum AudioMicrophonePermission {
    static func authorize(status: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .audio),
                          request: () async -> Bool = { await AVCaptureDevice.requestAccess(for: .audio) }) async -> Bool {
        switch status {
        case .authorized: return true
        case .notDetermined:
            let requestID = UUID()
            PermissionPresentation.announce(.request(.microphone, id: requestID))
            let allowed = await request()
            PermissionPresentation.announce(.returned(.microphone, allowed, id: requestID))
            return allowed
        default: return false
        }
    }
}
