#if DEBUG
import Foundation

enum LocalSupportSelfTest {
    static func run() -> Bool {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        do {
            try journal(home.appendingPathComponent("logs/journal.log"))
            try registration()
            Swift.print("[LOCAL-SUPPORT-TEST] journal consent/rotation/clear and login registration/rollback pass; no user paths or launchctl")
            return true
        } catch {
            Swift.print("[LOCAL-SUPPORT-TEST] FAIL: \(error)")
            return false
        }
    }

    private struct Failed: Error { let assertion: String }

    private static func require(_ condition: Bool, _ assertion: String) throws {
        if !condition { throw Failed(assertion: assertion) }
    }

    private static func journal(_ file: URL) throws {
        let clock = { Date(timeIntervalSince1970: 0) }
        let rotationSize = 80
        let writer = DiagnosticJournal(location: file, enabled: false, limit: UInt64(rotationSize), now: clock)
        var consent = false
        writer.append("not opted in")
        try require(writer.byteSize == 0 && !FileManager.default.fileExists(atPath: file.path), "no write before consent")
        writer.setEnabled(true) { consent = true }
        writer.append(String(repeating: "a", count: rotationSize))
        try require(consent && writer.byteSize > rotationSize, "rotation occurs before the next record, not mid-record")
        writer.append("latest-内容")
        let rotated = try String(contentsOf: file, encoding: .utf8)
        try require(rotated.hasSuffix(" latest-内容\n") && !rotated.contains("aaaa"), "truncate then append without losing latest record")
        writer.setEnabled(false) { consent = false }
        writer.append("hidden")
        try require(!consent && writer.byteSize == rotated.utf8.count, "disable keeps existing output but drops writes")
        let muted = DiagnosticJournal(location: file, enabled: true, suppressed: true, now: clock)
        muted.setEnabled(true) { consent = true }
        muted.append("fixture-only")
        muted.clear()
        let unchanged = try String(contentsOf: file, encoding: .utf8)
        try require(!consent && unchanged == rotated, "self-tests must not write, clear, or change consent")
        writer.setEnabled(true)
        writer.clear()
        try require(FileManager.default.fileExists(atPath: file.path) && writer.byteSize == 0, "clear while enabled recreates an empty journal")
        writer.setEnabled(false)
        writer.clear()
        try require(!FileManager.default.fileExists(atPath: file.path), "clear while disabled removes without reopening")


        var externalConsent = false
        let consentFile = file.appendingPathExtension("consent")
        let currentConsent = DiagnosticJournal(location: consentFile, enabled: false, now: clock,
                                               consent: { externalConsent })
        currentConsent.append("disabled")
        try require(currentConsent.byteSize == 0, "current consent starts disabled")
        externalConsent = true
        currentConsent.append("allowed")
        let allowedSize = currentConsent.byteSize
        try require(allowedSize > 0, "external opt-in is reflected without a stale cached state")
        externalConsent = false
        currentConsent.append("revoked")
        try require(currentConsent.byteSize == allowedSize, "revocation drops subsequent records")
        currentConsent.clear()
        try require(!FileManager.default.fileExists(atPath: consentFile.path), "revoked consent does not reopen on clear")

        let concurrent = DiagnosticJournal(location: file, enabled: true, now: clock)
        DispatchQueue.concurrentPerform(iterations: 80) { concurrent.append("entry-\($0)") }
        let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
        try require(lines.count == 80 && Set(lines).count == 80, "concurrent entries stay complete")
    }

    private static func registration() throws {
        var modern: LoginRegistration.Status = .notRegistered
        var legacy: LoginRegistration.Status = .requiresApproval
        var registerResult: LoginRegistration.Status = .enabled
        var fails = false
        var actions: [String] = []
        let agent = LoginRegistration(status: { modern }, legacyStatus: { legacy }, register: {
            actions.append("register")
            if fails { throw Failed(assertion: "register failed") }
            modern = registerResult
        }, unregister: { actions.append("unregister"); modern = .notRegistered }, removeLegacy: {
            actions.append("remove-legacy"); legacy = .notFound
        })
        try agent.migrateIfAllowed()
        try require(actions.isEmpty && !agent.isRequested, "system denial is not bypassed at launch")
        legacy = .enabled
        fails = true
        do { try agent.setEnabled(true); throw Failed(assertion: "unexpected success") }
        catch let failure as Failed { try require(failure.assertion == "register failed", "propagate OS failure") }
        try require(actions == ["register"] && legacy == .enabled, "registration failure preserves active legacy entry")
        fails = false; actions.removeAll(); registerResult = .requiresApproval
        try agent.migrateIfAllowed()
        try require(actions == ["register"] && legacy == .enabled && agent.isRequested, "keep old active entry until approved")
        modern = .enabled; actions.removeAll()
        try agent.migrateIfAllowed()
        try require(actions == ["remove-legacy"] && legacy == .notFound, "approved replacement retires legacy entry")
        actions.removeAll()
        try agent.setEnabled(false)
        try require(actions == ["remove-legacy", "unregister"] && !agent.isRequested, "disable removes both registration paths")
        legacy = .requiresApproval; actions.removeAll()
        try agent.setEnabled(true)
        try require(actions == ["register", "remove-legacy"] && modern == .requiresApproval,
                    "explicit enable stages the main app and clears only its denied legacy entry")
        let app = URL(fileURLWithPath: "/Applications/Keyline.app")
        let label = "local.fixture"
        func declaration(_ args: [String]) throws -> Data {
            try PropertyListSerialization.data(fromPropertyList: ["Label": label, "ProgramArguments": args, "RunAtLoad": true], format: .xml, options: 0)
        }
        let owned = try declaration(["/usr/bin/open", app.path])
        let other = try declaration(["/usr/bin/open", "/Applications/Other.app"])
        try require(LaunchAtLogin.ownsLegacyDeclaration(owned, label: label, application: app)
                    && !LaunchAtLogin.ownsLegacyDeclaration(other, label: label, application: app), "only an owned legacy declaration may be removed")
    }
}
#endif
