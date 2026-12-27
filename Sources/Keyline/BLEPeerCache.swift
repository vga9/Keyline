import Foundation

/// A hint for CoreBluetooth lookup, never proof that a peer is suitable.
struct BLEPeerCache {
    let file: URL

    init(filename: String) {
        // Cache hints are not pairing records; historical hints migrate once at startup.
        self.init(file: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Keyline/Devices", isDirectory: true)
            .appendingPathComponent(filename))
    }

    init(file: URL) { self.file = file }

    func load() -> UUID? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        // A UUID plus normal line endings fits comfortably in this bound.
        guard let bytes = try? handle.read(upToCount: 129), bytes.count <= 128,
              let text = String(data: bytes, encoding: .utf8) else { return nil }
        return UUID(uuidString: text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    func remember(_ peer: UUID) {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(peer.uuidString.utf8).write(to: file, options: .atomic)
        } catch {
            // A cache failure must not interrupt an active device session.
        }
    }
}
