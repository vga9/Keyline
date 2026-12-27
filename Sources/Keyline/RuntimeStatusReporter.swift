import Foundation

/// Optional last-known diagnostic snapshot. Called only on the main thread;
/// encoding, replacement and removal are serialized on the utility queue.
final class RuntimeStatusReporter {
    private let file: URL
    private let worker: DispatchQueue
    private let slot = DispatchSemaphore(value: 1)
    private var wasEnabled: Bool?
    private var lastQueuedAt: TimeInterval = -.infinity

    init(file: URL, worker: DispatchQueue = DispatchQueue(label: "com.keyline.runtime-status", qos: .utility)) {
        self.file = file
        self.worker = worker
    }

    func update(enabled: Bool, now: TimeInterval = ProcessInfo.processInfo.systemUptime,
                snapshot: () -> [String: Any]) {
        if !enabled {
            if wasEnabled != false {
                worker.async { [file] in try? FileManager.default.removeItem(at: file) }
                lastQueuedAt = -.infinity
            }
            wasEnabled = false
            return
        }
        wasEnabled = true
        guard now - lastQueuedAt >= 1, slot.wait(timeout: .now()) == .success else { return }
        lastQueuedAt = now
        // Snapshot values, not controller references, leave the main thread.
        let values = snapshot()
        worker.async(execute: DispatchWorkItem { [file, slot] in
            defer { slot.signal() }
            guard let data = try? JSONSerialization.data(withJSONObject: values, options: [.sortedKeys]) else { return }
            try? data.write(to: file, options: .atomic)
        })
    }
}

#if DEBUG
extension RuntimeStatusReporter {
    static func selfTest() -> Bool {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let file = folder.appendingPathComponent("runtime-status.json")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: folder) }
            try Data("old".utf8).write(to: file)
            let worker = DispatchQueue(label: "com.keyline.test.runtime-status")
            let reporter = RuntimeStatusReporter(file: file, worker: worker)
            var reads = 0
            func update(_ enabled: Bool, _ now: TimeInterval) {
                reporter.update(enabled: enabled, now: now) { reads += 1; return ["sample": reads] }
            }
            for time in 0..<100 { update(false, Double(time)) }
            worker.sync {}
            guard reads == 0, !FileManager.default.fileExists(atPath: file.path) else { return false }
            worker.suspend()
            for time in 100..<1000 { update(true, Double(time)) }
            worker.resume()
            worker.sync {}
            guard reads == 1, (try String(contentsOf: file, encoding: .utf8)) == #"{"sample":1}"# else { return false }
            // Disabling while a write is waiting must remove that snapshot too.
            worker.suspend()
            update(true, 1000)
            update(false, 1000)
            worker.resume()
            worker.sync {}
            return reads == 2 && !FileManager.default.fileExists(atPath: file.path)
        } catch { return false }
    }
}
#endif
