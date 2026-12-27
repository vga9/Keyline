import AppKit
import Combine
import CryptoKit
import Darwin
import Security
import KeylinePointerModule

/// Prepares one official release for a Finder handoff. Never installs, launches, or replaces an app.
enum OptionalPointerHostInstaller {
    enum Failure: Error { case download, integrity, staging, signature }
    private static let filename = "Hammerspoon-1.1.1.zip"
    static let source = URL(string: "https://github.com/Hammerspoon/hammerspoon/releases/download/1.1.1/\(filename)")!
    private static let size = 9_704_557
    // The exact upstream release asset and its verified Developer ID team are pinned together.
    private static let digest = "11bb1c90faf5427f37c7bd4fe7eab9774ae43e1d5cb020c5b3088dac32849efa"
    static let directoryName = PointerModule.hostInstallStagingDirectoryName
    private static var directory: URL { AppStorage.applicationSupportDirectory.appendingPathComponent(directoryName, isDirectory: true) }

    static func allowsRedirect(from: URL?, to: URL?) -> Bool {
        guard from == source, let to, to.scheme == "https", to.host == "release-assets.githubusercontent.com",
              to.port == nil, to.user == nil, to.password == nil else { return false }
        return to.path.hasPrefix("/github-production-release-asset/")
    }

    private final class Redirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(allowsRedirect(from: response.url, to: request.url) ? request : nil)
        }
    }

    static func prepare() async throws -> URL {
        let worker = Task.detached(priority: .utility) {
            let bytes = try await download()
            try Task.checkCancellation()
            guard matchesArchive(bytes) else { throw Failure.integrity }
            let fileManager = FileManager.default
            let root = directory
            try fileManager.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            guard let info = try? root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  info.isDirectory == true, info.isSymbolicLink == false else { throw Failure.staging }
            // Only retain the current stage. Prune abandoned, app-owned UUID directories on the next explicit request.
            for previous in try fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
                removeStage(previous)
            }
            let stage = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try fileManager.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            var keep = false
            defer { if !keep { removeStage(stage) } }
            let zip = stage.appendingPathComponent(filename)
            try bytes.write(to: zip, options: .withoutOverwriting)
            try await extract(zip, into: stage)
            try fileManager.removeItem(at: zip)
            let app = stage.appendingPathComponent("Hammerspoon.app", isDirectory: true)
            guard verifiesSignature(app) else { throw Failure.signature }
            let attribute = "0081;\(String(Int(Date().timeIntervalSince1970), radix: 16));Keyline;"
            let result = attribute.utf8CString.withUnsafeBufferPointer { value in
                setxattr(app.path, "com.apple.quarantine", value.baseAddress, value.count - 1, 0, XATTR_NOFOLLOW)
            }
            guard result == 0 else { throw Failure.staging }
            try Task.checkCancellation()
            keep = true
            return app
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }

    static func discard(_ app: URL) { removeStage(app.deletingLastPathComponent()) }

    private static func removeStage(_ stage: URL) {
        guard stage.deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL,
              UUID(uuidString: stage.lastPathComponent) != nil,
              (try? directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false else { return }
        let stagePath = stage.resolvingSymlinksInPath().standardizedFileURL.path
        let hasRunningCopy = NSRunningApplication.runningApplications(withBundleIdentifier: "org.hammerspoon.Hammerspoon")
            .contains { running in
                guard !running.isTerminated else { return false }
                guard let bundle = running.bundleURL else { return true }
                let path = bundle.resolvingSymlinksInPath().standardizedFileURL
                return path.path.hasPrefix(stagePath + "/") || path.pathComponents.contains("AppTranslocation")
            }
        guard !hasRunningCopy else { return }
        try? FileManager.default.removeItem(at: stage)
    }

    private static func download() async throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 600
        let session = URLSession(configuration: config, delegate: Redirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (stream, response) = try await session.bytes(from: source)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              allowsRedirect(from: source, to: http.url), response.expectedContentLength <= Int64(size) else { throw Failure.download }
        var data = Data(capacity: size)
        for try await byte in stream {
            guard data.count < size else { throw Failure.integrity }
            data.append(byte)
        }
        return data
    }

    private static func matchesArchive(_ data: Data) -> Bool {
        data.count == size && SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() == digest
    }

    private static func extract(_ zip: URL, into directory: URL) async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-x", "-k", zip.path, directory.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer { if process.isRunning { process.terminate(); process.waitUntilExit() } }
        let deadline = ContinuousClock.now + .seconds(20)
        while process.isRunning && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        guard !process.isRunning, process.terminationReason == .exit, process.terminationStatus == 0 else { throw Failure.staging }
    }

    private static func verifiesSignature(_ app: URL) -> Bool {
        guard let info = try? app.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              info.isDirectory == true, info.isSymbolicLink == false else { return false }
        let requirementText = "anchor apple generic and identifier \"org.hammerspoon.Hammerspoon\" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"VQCYSNZB89\""
        var code: SecStaticCode?
        var requirement: SecRequirement?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(requirementText as CFString, [], &requirement) == errSecSuccess,
              let requirement else { return false }
        return SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode), requirement) == errSecSuccess
    }

    #if DEBUG
    static func selfTest() -> Bool {
        let cdn = URL(string: "https://release-assets.githubusercontent.com/github-production-release-asset/345/test")!
        let unsigned = Bundle.main.bundleURL
        return allowsRedirect(from: source, to: cdn)
            && !allowsRedirect(from: cdn, to: cdn)
            && !allowsRedirect(from: source, to: URL(string: "http://release-assets.githubusercontent.com/github-production-release-asset/345/test"))
            && !allowsRedirect(from: source, to: URL(string: "https://release-assets.githubusercontent.com.invalid/github-production-release-asset/345/test"))
            && !matchesArchive(Data()) && !matchesArchive(Data(count: size)) && !verifiesSignature(unsigned)
    }
    #endif
}

/// One explicit request at a time. A cancelled download cannot reveal Finder,
/// and a queued retry waits for the prior worker to leave shared staging.
@MainActor final class PointerHostPreparation: ObservableObject {
    enum Phase: Equatable { case idle, preparing, prepared(URL), failed }
    @Published private(set) var phase: Phase
    private var generation = 0
    private var task: Task<Void, Never>?
    private let prepare: () async throws -> URL
    private let discard: (URL) -> Void

    init(phase: Phase = .idle,
         prepare: @escaping () async throws -> URL = OptionalPointerHostInstaller.prepare,
         discard: @escaping (URL) -> Void = OptionalPointerHostInstaller.discard) {
        self.phase = phase; self.prepare = prepare; self.discard = discard
    }

    @discardableResult func start(reveal: @escaping (URL) -> Void) -> Task<Void, Never>? {
        guard phase != .preparing else { return nil }
        let previous = task, prepare = prepare, discard = discard
        generation += 1
        let request = generation
        phase = .preparing
        let work = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled else { return }
            do {
                let app = try await prepare()
                guard let self, !Task.isCancelled, generation == request else { discard(app); return }
                task = nil
                phase = .prepared(app)
                reveal(app)
            } catch {
                guard let self, !Task.isCancelled, generation == request else { return }
                task = nil; phase = .failed
            }
        }
        task = work
        return work
    }

    func cancel() {
        generation += 1
        task?.cancel()
        phase = .idle
    }

    func installed() {
        if case .prepared(let app) = phase { discard(app) }
        if phase != .idle { cancel() }
    }
}

#if DEBUG
extension PointerHostPreparation {
    static func cancellationSelfTest() async -> Bool {
        let stale = URL(fileURLWithPath: "/fixture/first/Hammerspoon.app")
        let fresh = URL(fileURLWithPath: "/fixture/retry/Hammerspoon.app")
        var entered: CheckedContinuation<Void, Never>?
        var staged: CheckedContinuation<URL, Never>?
        var calls = 0, revealed: [URL] = [], discarded: [URL] = []
        let request = PointerHostPreparation(prepare: {
            calls += 1
            if calls == 1 {
                return await withCheckedContinuation { continuation in
                    staged = continuation
                    entered?.resume(); entered = nil
                }
            }
            return fresh
        }, discard: { discarded.append($0) })
        let first = request.start { revealed.append($0) }
        await withCheckedContinuation { entered = $0 }
        request.cancel()
        let returnedToIdle = request.phase == .idle
        let retry = request.start { revealed.append($0) }
        let serialized = calls == 1 && request.phase == .preparing
        staged?.resume(returning: stale); staged = nil
        await first?.value; await retry?.value
        return returnedToIdle && serialized && request.phase == .prepared(fresh)
            && revealed == [fresh] && discarded == [stale]
    }
}
#endif
