import AppKit

/// Read the reason on the original launch event, never infer it from a saved
/// login preference (users can still launch manually with that preference on).
enum LaunchPresentation {
    static func showsMainWindow(event: NSAppleEventDescriptor?) -> Bool {
        !(event?.eventID == kAEOpenApplication &&
          event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem)
    }
}
