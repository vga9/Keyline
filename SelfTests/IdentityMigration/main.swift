import Foundation

// No NSApplication, standard preferences, real HOME, devices, launchctl or TCC.
enum L10n { static func text(_ chinese: String, _ english: String) -> String { chinese } }
struct Failed: Error { let label: String }
var count = 0
func check(_ value: @autoclosure () throws -> Bool, _ label: String) throws {
    count += 1
    guard try value() else { throw Failed(label: label) }
}
if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--hold-lock" {
    let held = try SingleInstanceLock(url: URL(fileURLWithPath: CommandLine.arguments[2]))
    withExtendedLifetime(held) {
        FileHandle.standardOutput.write(Data("ready\n".utf8))
        _ = FileHandle.standardInput.readDataToEndOfFile()
    }
    exit(0)
}
let fm = FileManager.default
let home = fm.temporaryDirectory.appendingPathComponent("keyline-identity-" + UUID().uuidString)
defer { try? fm.removeItem(at: home) }
do {
    let legacy = LegacyIdentityMigration.self
    let rawArchive = Data([0, 1, 255]) // Deliberately invalid archive must remain invalid, not turn into defaults.
    let old: [String: Any] = [legacy.languageKey: "en", "remoteSchemes.v1": rawArchive,
                             "remoteInputEnabled": true, "keyline.remoteGain": 0.6]
    let first = legacy.preferences(legacy: old, current: nil)!
    try check(first["remoteSchemes.v1"] as? Data == rawArchive, "archive bytes, including bad archives, preserved")
    try check(first[legacy.currentLanguageKey] as? String == "en", "old language mapped")
    try check(first[legacy.languageKey] == nil, "old language key not written")
    try check(first["keyline.audioEnabled"] == nil, "runtime flag cannot create audio consent")
    try check(first["keyline.remoteGain"] as? Double == 0.6, "gain retained")
    let newer: [String: Any] = [legacy.currentLanguageKey: "system", "remoteSchemes.v1": Data([9]), "keyline.remoteGain": 0.2]
    let merged = legacy.preferences(legacy: old, current: newer)!
    try check(merged[legacy.currentLanguageKey] as? String == "system", "explicit system language wins")
    try check(merged["remoteSchemes.v1"] as? Data == Data([9]), "current archive wins")
    try check(merged["keyline.remoteGain"] as? Double == 0.2, "current gain wins")
    try check(legacy.preferences(legacy: old, current: first) == nil, "second migration is a no-op")
    try check(legacy.preferences(legacy: nil, current: nil)?[legacy.completionKey] as? Int == 1, "empty install gets completion marker")
    try check(legacy.preferences(legacy: [legacy.languageKey: "unknown"], current: nil)?[legacy.currentLanguageKey] == nil, "invalid old language ignored")
    try check(!fm.fileExists(atPath: legacy.lockURL(home: home).path), "fresh fixture begins without compatibility lock")
    try check(!fm.fileExists(atPath: legacy.supportDirectory(home: home).path), "inspection creates no old directory")

    let source = legacy.peerFile(home: home)
    let destination = home.appendingPathComponent("Library/Application Support/Keyline/Devices/g9-peer-uuid.txt")
    try fm.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
    let peer = UUID().uuidString
    try Data((peer + "\n").utf8).write(to: source)
    let neighbor = source.deletingLastPathComponent().appendingPathComponent("unrelated.txt")
    try Data("keep".utf8).write(to: neighbor)
    var committed: [String: Any]?
    try legacy.migrate(legacy: old, current: nil, home: home) { committed = $0 }
    try check(try String(contentsOf: destination, encoding: .utf8) == peer, "exact valid cache migrated")
    try check(fm.fileExists(atPath: source.path), "old cache not removed")
    try check(try String(contentsOf: neighbor, encoding: .utf8) == "keep", "unrelated neighbors untouched")
    try check(committed?[legacy.completionKey] as? Int == 1, "completion follows cache publication")
    try Data("current-invalid".utf8).write(to: destination)
    try legacy.copyPeerIfMissing(from: source, to: destination)
    try check(try String(contentsOf: destination, encoding: .utf8) == "current-invalid", "existing invalid destination not overwritten")
    try fm.removeItem(at: destination)
    try Data(String(repeating: "x", count: 129).utf8).write(to: source)
    try legacy.copyPeerIfMissing(from: source, to: destination)
    try check(!fm.fileExists(atPath: destination.path), "oversized old cache rejected")
    try Data("invalid".utf8).write(to: source)
    try legacy.copyPeerIfMissing(from: source, to: destination)
    try check(!fm.fileExists(atPath: destination.path), "invalid old cache rejected")
    try fm.removeItem(at: source)
    let target = home.appendingPathComponent("do-not-follow")
    try Data(peer.utf8).write(to: target)
    try fm.createSymbolicLink(at: source, withDestinationURL: target)
    try legacy.copyPeerIfMissing(from: source, to: destination)
    try check(!fm.fileExists(atPath: destination.path), "source symlink rejected")
    try fm.removeItem(at: source)
    try Data(peer.utf8).write(to: source)
    let blocker = home.appendingPathComponent("not-a-directory")
    try Data().write(to: blocker)
    do {
        try legacy.copyPeerIfMissing(from: source, to: blocker.appendingPathComponent("peer"))
        throw Failed(label: "cache publication failure must throw")
    } catch is Failed { throw Failed(label: "cache publication failure silently succeeded") }
      catch { try check(fm.fileExists(atPath: source.path), "write failure retains source") }
    committed = nil
    do {
        try legacy.migrate(legacy: old, current: nil, home: home) { _ in throw Failed(label: "injected commit failure") }
    } catch { try check(committed == nil, "commit failure not marked complete") }
    try legacy.migrate(legacy: old, current: nil, home: home) { committed = $0 }
    try check(committed != nil, "interrupted migration retries")

    let lockURL = legacy.supportDirectory(home: home).appendingPathComponent("instance.lock")
    var oldLock: SingleInstanceLock? = try SingleInstanceLock(url: lockURL)
    try check(legacy.lockURL(home: home) == lockURL, "upgrade finds exact old lock")
    do {
        _ = try SingleInstanceLock(url: legacy.lockURL(home: home))
        throw Failed(label: "two legacy owners")
    } catch SingleInstanceLock.LockError.alreadyRunning {
        try check(oldLock != nil, "active old lock blocks new version before migration")
    }
    oldLock = nil
    let bridgeLock = try SingleInstanceLock(url: lockURL)
    _ = bridgeLock
    try check(fm.fileExists(atPath: lockURL.path), "lock inode retained after release")
    let newLockURL = home.appendingPathComponent("Library/Application Support/Keyline/instance.lock")
    let newLock = try SingleInstanceLock(url: newLockURL)
    _ = newLock
    do {
        _ = try SingleInstanceLock(url: newLockURL)
        throw Failed(label: "two new owners")
    } catch SingleInstanceLock.LockError.alreadyRunning { try check(true, "two new versions remain exclusive") }
    let childFile = home.appendingPathComponent("child.lock")
    let child = Process()
    child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    child.arguments = ["--hold-lock", childFile.path]
    let input = Pipe(), output = Pipe()
    child.standardInput = input; child.standardOutput = output
    try child.run()
    defer { if child.isRunning { child.terminate(); child.waitUntilExit() } }
    try check(try output.fileHandleForReading.read(upToCount: 6) == Data("ready\n".utf8), "separate process acquired old-version lock")
    do {
        _ = try SingleInstanceLock(url: childFile)
        throw Failed(label: "cross-process double owner")
    } catch SingleInstanceLock.LockError.alreadyRunning { try check(true, "real other process blocks new capture") }
    try input.fileHandleForWriting.close()
    child.waitUntilExit()
    let recovered = try SingleInstanceLock(url: childFile)
    _ = recovered
    try check(child.terminationStatus == 0, "process exit releases lock without unlinking inode")
    print("PASS: \(count) identity migration cases; isolated filesystem and in-memory preferences only")
} catch {
    fputs("FAIL: \(error)\n", stderr)
    exit(1)
}
