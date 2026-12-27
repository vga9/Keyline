import XCTest
@testable import KeylineInput

final class HeldInputControllerTests: XCTestCase {
    func testHoldAndReverseReleaseWithoutDuplicateDown() {
        var events: [String] = []
        let input = HeldInputController<String, String> { batch in
            events += batch.map { "\($0.output):\($0.down)" }; return true
        }
        input.press("remote", outputs: ["cmd", "return"])
        input.press("remote", outputs: ["space"])
        XCTAssertEqual(events, ["cmd:true", "return:true"])
        input.release("remote")
        input.release("remote")
        XCTAssertEqual(events, ["cmd:true", "return:true", "return:false", "cmd:false"])
        XCTAssertTrue(input.activeInputs.isEmpty)
    }

    func testUnmatchedDownCannotAcquireBindingDuringHold() {
        var batches = 0
        let input = HeldInputController<Int, String> { _ in batches += 1; return true }
        input.press(1, outputs: [])
        input.press(1, outputs: ["A"])
        input.release(1)
        XCTAssertEqual(batches, 0)
        input.press(1, outputs: ["A"])
        XCTAssertEqual(batches, 1)
    }

    func testSharedOutputsAreReleasedByLastOwnerOnly() {
        var events: [String] = []
        let input = HeldInputController<Int, String> { batch in
            events += batch.map { "\($0.output):\($0.down)" }; return true
        }
        input.press(1, outputs: ["cmd", "A"])
        input.press(2, outputs: ["cmd", "B"])
        input.releaseAll { $0 == 1 }
        XCTAssertEqual(events, ["cmd:true", "A:true", "B:true", "A:false"])
        input.releaseAll()
        XCTAssertEqual(events.suffix(2), ["B:false", "cmd:false"])
        XCTAssertTrue(input.activeInputs.isEmpty)
    }

    func testFailedPreparationDoesNotCreatePartialOwnership() {
        var allowed = false, batches = 0
        let input = HeldInputController<Int, String> { _ in batches += 1; return allowed }
        XCTAssertFalse(input.press(1, outputs: ["cmd", "Q"]))
        allowed = true
        input.press(1, outputs: ["Q"])
        input.release(1)
        XCTAssertEqual(batches, 1)
        input.press(1, outputs: ["cmd", "Q"])
        allowed = false
        XCTAssertFalse(input.release(1))
        XCTAssertEqual(input.activeInputs, [1])
        allowed = true
        XCTAssertTrue(input.releaseAll())
        XCTAssertTrue(input.activeInputs.isEmpty)
    }

    func testCancellationConsumesRestOfHoldUntilPhysicalRelease() {
        var events: [String] = []
        let input = HeldInputController<Int, String> { batch in
            events += batch.map { "\($0.output):\($0.down)" }; return true
        }
        input.press(1, outputs: ["A"])
        input.cancel(1)
        input.press(1, outputs: ["B"])
        XCTAssertEqual(events, ["A:true", "A:false"])
        input.release(1)
        input.press(1, outputs: ["B"])
        XCTAssertEqual(events.last, "B:true")
        input.releaseAll()
    }

    func testFailedCancellationRetriesWithoutReacquiringBinding() {
        var allowed = true, events: [String] = []
        let input = HeldInputController<Int, String> { batch in
            guard allowed else { return false }
            events += batch.map { "\($0.output):\($0.down)" }; return true
        }
        input.press(1, outputs: ["A"])
        allowed = false
        XCTAssertFalse(input.cancel(1))
        XCTAssertFalse(input.retryReleases())
        allowed = true
        XCTAssertTrue(input.retryReleases())
        input.press(1, outputs: ["B"])
        XCTAssertEqual(events, ["A:true", "A:false"])
        input.release(1)
        input.press(1, outputs: ["B"])
        input.retryReleases()
        XCTAssertEqual(events.last, "B:true", "retry must not release a healthy hold")
        allowed = false
        XCTAssertFalse(input.release(1))
        allowed = true
        XCTAssertTrue(input.retryReleases())
        XCTAssertTrue(input.activeInputs.isEmpty)
        XCTAssertEqual(events.last, "B:false")
    }

    func testConfigurationChangeAfterFailedPhysicalUpDoesNotSwallowNextPress() {
        var allowed = true, events: [String] = []
        let input = HeldInputController<Int, String> { batch in
            guard allowed else { return false }
            events += batch.map { "\($0.output):\($0.down)" }; return true
        }
        input.press(1, outputs: ["A"])
        allowed = false
        XCTAssertFalse(input.release(1))
        XCTAssertFalse(input.cancel(1))
        allowed = true
        input.retryReleases()
        input.press(1, outputs: ["B"])
        XCTAssertEqual(events, ["A:true", "A:false", "B:true"])
        input.releaseAll()
    }

    func testRepeatPreservesModifierOwnershipAndReleaseBalance() {
        var changes: [HeldInputController<Int, String>.Change] = []
        let input = HeldInputController<Int, String> { changes += $0; return true }
        input.press(1, outputs: ["cmd", "right"])
        XCTAssertTrue(input.repeatLastOutput(1))
        XCTAssertTrue(input.repeatLastOutput(1))
        XCTAssertEqual(changes.map(\.output), ["cmd", "right", "right", "right"])
        XCTAssertEqual(changes.map(\.isRepeat), [false, false, true, true])
        input.release(1)
        XCTAssertEqual(changes.suffix(2).map(\.output), ["right", "cmd"])
        XCTAssertFalse(input.repeatLastOutput(1))
    }

    func testCanceledAndFailedDownNeverRepeatOrLeakOwnership() {
        var allowed = false
        let input = HeldInputController<Int, String> { _ in allowed }
        XCTAssertFalse(input.press(1, outputs: ["A"]))
        XCTAssertFalse(input.repeatLastOutput(1))
        input.release(1)
        allowed = true
        input.press(1, outputs: ["A"])
        allowed = false
        XCTAssertFalse(input.repeatLastOutput(1))
        XCTAssertEqual(input.activeInputs, [1])
        XCTAssertFalse(input.release(1))
        XCTAssertFalse(input.repeatLastOutput(1))
        allowed = true
        input.retryReleases()
        input.press(1, outputs: ["B"])
        input.cancel(1)
        XCTAssertFalse(input.repeatLastOutput(1))
        input.releaseAll()
    }

    func testCleanupUsesReversePressOrderAndDeduplicatesOutputs() {
        var events: [String] = []
        let input = HeldInputController<Int, String> { batch in
            events += batch.map { "\($0.output):\($0.down)" }; return true
        }
        input.press(1, outputs: ["shift", "A", "A"])
        input.press(2, outputs: ["B"])
        input.releaseAll()
        XCTAssertEqual(events, ["shift:true", "A:true", "B:true", "B:false", "A:false", "shift:false"])
    }
}
