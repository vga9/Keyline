import Foundation

/// Opt-in, serialized local journal. Check the size of the active file once
/// per open, then account for appended bytes without a stat on every event.
final class DiagnosticJournal {
    private struct Stream {
        let file: FileHandle
        var bytes: UInt64
    }

    private let mutex = NSLock()
    private let location: URL
    private let limit: UInt64
    private let suppressed: Bool
    private let now: () -> Date
    private let consent: (() -> Bool)?
    private var enabled: Bool
    private var stream: Stream?

    init(location: URL, enabled: Bool, limit: UInt64 = 5 * 1_024 * 1_024,
         suppressed: Bool = false, now: @escaping () -> Date = Date.init,
         consent: (() -> Bool)? = nil) {
        self.location = location
        self.enabled = enabled
        self.limit = limit
        self.suppressed = suppressed
        self.now = now
        self.consent = consent
    }

    func setEnabled(_ enabled: Bool, persist: () -> Void = {}) {
        guard !suppressed else { return }
        mutex.withLock {
            persist()
            self.enabled = enabled
            if enabled { prepareStream() } else { retireStream() }
        }
    }

    func append(_ message: String) {
        guard !suppressed else { return }
        mutex.withLock {
            guard consent?() ?? enabled else { retireStream(); return }
            prepareStream()
            guard var stream else { return }
            let record = Data("[\(now())] \(message)\n".utf8)
            do {
                if stream.bytes >= limit {
                    try stream.file.truncate(atOffset: 0)
                    try stream.file.seek(toOffset: 0)
                    stream.bytes = 0
                }
                try stream.file.write(contentsOf: record)
                stream.bytes += UInt64(record.count)
                self.stream = stream
            } catch { retireStream() }
        }
    }

    func clear() {
        guard !suppressed else { return }
        mutex.withLock {
            retireStream()
            try? FileManager.default.removeItem(at: location)
            if consent?() ?? enabled { prepareStream() }
        }
    }

    var byteSize: UInt64 {
        guard !suppressed else { return 0 }
        return mutex.withLock {
            // Read current metadata, not a value cached on the URL before rotation.
            let attributes = try? FileManager.default.attributesOfItem(atPath: location.path)
            return (attributes?[.size] as? NSNumber)?.uint64Value ?? 0
        }
    }

    private func prepareStream() {
        guard stream == nil else { return }
        do {
            let fs = FileManager.default
            try fs.createDirectory(at: location.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !fs.fileExists(atPath: location.path) {
                try Data().write(to: location, options: .withoutOverwriting)
            }
            let handle = try FileHandle(forWritingTo: location)
            do { stream = Stream(file: handle, bytes: try handle.seekToEnd()) }
            catch { try? handle.close() }
        } catch { /* Diagnostics must not interfere with input. */ }
    }

    private func retireStream() {
        let previous = stream
        stream = nil
        try? previous?.file.close()
    }
}

enum Log {
    private static let journal = DiagnosticJournal(
        location: AppStorage.logFile, enabled: AppStorage.loggingEnabled,
        suppressed: CommandLine.arguments.contains { $0.hasSuffix("-self-test") },
        consent: { AppStorage.loggingEnabled }
    )

    static var isEnabled: Bool { AppStorage.loggingEnabled }
    static var byteSize: UInt64 { journal.byteSize }

    static func setEnabled(_ enabled: Bool) {
        journal.setEnabled(enabled) { AppStorage.loggingEnabled = enabled }
    }

    #if DEBUG || RECORDING_VALIDATION
    static var testDetailedDiagnostics = false
    static var testDetailObserver: ((String) -> Void)?
    #endif

    /// Opt-in event metadata only: never pass captured text or audio samples.
    static func detail(_ message: @autoclosure () -> String) {
        #if DEBUG || RECORDING_VALIDATION
        if testDetailedDiagnostics {
            testDetailObserver?(message())
            return
        }
        #endif
        if KeylineDiagnostics.collectionEnabled && KeylineDiagnostics.current == .detailed {
            let text = message()
            #if DEBUG || RECORDING_VALIDATION
            testDetailObserver?(text)
            #endif
            journal.append(text)
        }
    }

    static func write(_ message: String) { journal.append(message) }
    static func clear() { journal.clear() }
}

func print(_ message: String) { Log.write(message) }
