import Foundation
import IOKit.pwr_mgt

/// Physical input activity, independent of profile resolution and synthetic output.
/// Uses the system's display-idle timeout, never a permanent keep-awake assertion.
final class RemoteUserActivity {
    private var assertionID = IOPMAssertionID(kIOPMNullAssertionID)
    private let declare: (inout IOPMAssertionID) -> IOReturn

    init(declare: @escaping (inout IOPMAssertionID) -> IOReturn = { id in
        IOPMAssertionDeclareUserActivity("Keyline physical remote input" as CFString,
                                       kIOPMUserActiveLocal, &id)
    }) {
        self.declare = declare
    }

    func receive(knownButton: Bool, down: Bool) {
        guard knownButton, down else { return }
        let result = declare(&assertionID)
        if result != kIOReturnSuccess {
            Log.detail("[USER-ACTIVITY] declaration failed code=\(result)")
        } else {
            Log.detail("[USER-ACTIVITY] physical press reported; screen response=unverified")
        }
    }

    deinit {
        if assertionID != IOPMAssertionID(kIOPMNullAssertionID) {
            IOPMAssertionRelease(assertionID)
        }
    }
}
