#if DEBUG
import Foundation

@MainActor
enum KeylineUpdateCheckSelfTest {
    static func run() async -> Bool {
        func log(_ message: String) {
            FileHandle.standardOutput.write(Data((message + "\n").utf8))
        }
        func release(buildToken: String) -> String {
            #"{"app":"keyline","version":"1.3.1","build":\#(buildToken)}"#
        }
        let siteBuild = release(buildToken: #""12495""#)
        let newerBuild = release(buildToken: #""12500""#)
        let cases: [(String, String?, String?, KeylineUpdateCheck.State, Int)] = [
            ("older", "12499", siteBuild, .current, 0),
            ("equal", "12495", siteBuild, .current, 0),
            ("older than dotted build", "12495.1", siteBuild, .current, 0),
            ("newer with the same version string", "12499", newerBuild, .idle, 1),
            ("network failure", "12499", nil, .unavailable, 0),
            ("wrong app", "12499", #"{"app":"other","version":"1.3.1","build":"12500"}"#, .unavailable, 0),
            ("missing app", "12499", #"{"version":"1.3.1","build":"12500"}"#, .unavailable, 0),
            ("nonstring app", "12499", #"{"app":true,"version":"1.3.1","build":"12500"}"#, .unavailable, 0),
            ("missing version", "12499", #"{"app":"keyline","build":"12500"}"#, .unavailable, 0),
            ("blank version", "12499", #"{"app":"keyline","version":" ","build":"12500"}"#, .unavailable, 0),
            ("nonstring version", "12499", #"{"app":"keyline","version":1,"build":"12500"}"#, .unavailable, 0),
            ("missing build", "12499", #"{"app":"keyline","version":"1.3.1"}"#, .unavailable, 0),
            ("bare integer build", "12499", release(buildToken: "12500"), .unavailable, 0),
            ("bare fractional build that rounds to 12500", "12499", release(buildToken: "12500.0000000000001"), .unavailable, 0),
            ("fractional build string", "12499", release(buildToken: #""12500.0000000000001""#), .unavailable, 0),
            ("exponent build string", "12499", release(buildToken: #""125e2""#), .unavailable, 0),
            ("leading zero build", "12499", release(buildToken: #""012500""#), .unavailable, 0),
            ("negative build", "12499", release(buildToken: #""-12500""#), .unavailable, 0),
            ("explicit plus build", "12499", release(buildToken: #""+12500""#), .unavailable, 0),
            ("whitespace in build", "12499", release(buildToken: #""12500 ""#), .unavailable, 0),
            ("non-ASCII digits", "12499", release(buildToken: #""１２５００""#), .unavailable, 0),
            ("empty build", "12499", release(buildToken: #""""#), .unavailable, 0),
            ("boolean build", "12499", release(buildToken: "true"), .unavailable, 0),
            ("build overflows Int", "12499", release(buildToken: #""9223372036854775808""#), .unavailable, 0),
            ("maximum build", "12499", release(buildToken: #""\#(Int.max)""#), .idle, 1),
            ("extra string field", "12499", #"{"app":"keyline","version":"1.3.1","build":"12500","extra":"value"}"#, .unavailable, 0),
            ("nested build only", "12499", #"{"app":"keyline","version":"1.3.1","extra":{"build":"12500"}}"#, .unavailable, 0),
            ("build-like text within version", "12499", #"{"version":"release, }","app":"keyline","build":"12495"}"#, .current, 0),
            ("escaped build key with whitespace", "12499", #" { "app" : "keyline", "\u0062uild" : "12500" , "version" : "1.3.1" } "#, .idle, 1),
            ("zero build", "12499", release(buildToken: #""0""#), .unavailable, 0),
            ("nonobject JSON", "12499", "[\(newerBuild)]", .unavailable, 0),
            ("malformed JSON", "12499", "{", .unavailable, 0),
            ("trailing comma", "12499", String(newerBuild.dropLast()) + ", \n} \r\n", .unavailable, 0),
            ("unknown installed build", nil, newerBuild, .unavailable, 0)
        ]
        var passed = true
        for (label, installed, payload, expected, expectedOpens) in cases {
            var opens = 0
            let check = KeylineUpdateCheck(installedBuild: installed, read: {
                guard let payload else { throw URLError(.notConnectedToInternet) }
                return Data(payload.utf8)
            }, openReleasePage: { opens += 1 })
            await check.check()
            let matched = check.state == expected && opens == expectedOpens
            log("[UPDATE-TEST] \(matched ? "PASS" : "FAIL") \(label) state=\(check.state) opens=\(opens)")
            passed = passed && matched
        }

        let (started, signalStart) = AsyncStream<Void>.makeStream()
        let (released, signalRelease) = AsyncStream<Void>.makeStream()
        var reads = 0
        var opens = 0
        let check = KeylineUpdateCheck(installedBuild: "12499", read: {
            reads += 1
            if reads == 1 {
                signalStart.yield(())
                var release = released.makeAsyncIterator()
                _ = await release.next()
            }
            return Data(newerBuild.utf8)
        }, openReleasePage: { opens += 1 })
        let first = Task { await check.check() }
        var start = started.makeAsyncIterator()
        _ = await start.next()
        let wasChecking = check.state == .checking
        await check.check()
        signalRelease.yield(())
        await first.value
        let deduplicated = wasChecking && reads == 1 && opens == 1 && check.state == .idle
        log("[UPDATE-TEST] \(deduplicated ? "PASS" : "FAIL") concurrent checks")
        return passed && deduplicated
    }
}
#endif
