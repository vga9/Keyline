import Foundation
import IOKit.hid
import KeylineHIDHelperCore
import KeylineHIDProtocol

/// The helper's only IOKit surface: match the G9N9N VID/PID, seize, forward
/// bounded legacy reports or element-level usage values, release held-input on
/// any collection topology change, and release the device when stopped.
final class IOKitHIDDeviceController: HIDHelperDeviceControlling {
    var onEvent: ((HIDHelperDeviceEvent) -> Void)?

    private final class Registration {
        weak var owner: IOKitHIDDeviceController?
        let manager: IOHIDManager

        init(_ owner: IOKitHIDDeviceController, manager: IOHIDManager) {
            self.owner = owner
            self.manager = manager
        }

        static func active(_ context: UnsafeMutableRawPointer?) -> IOKitHIDDeviceController? {
            guard let context else { return nil }
            let registration = Unmanaged<Registration>.fromOpaque(context).takeUnretainedValue()
            guard let owner = registration.owner, owner.registration === registration else { return nil }
            return owner
        }
    }

    private var registration: Registration?
    private var collections = HIDHelperCollectionTracker<IOHIDDevice>()
    private var forwarding = HIDHelperInputForwardingState()

    func start() -> HIDHelperManagerOpenResult {
        guard registration == nil else { return .failure(.busy) }
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatching(manager, [
            kIOHIDVendorIDKey: HIDHelperConstants.vendorID,
            kIOHIDProductIDKey: HIDHelperConstants.productID
        ] as CFDictionary)
        let next = Registration(self, manager: manager)
        let context = Unmanaged.passUnretained(next).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { context, result, _, device in
            Registration.active(context)?.matched(device, result: result)
        }, context)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { context, _, _, device in
            Registration.active(context)?.removed(device)
        }, context)
        IOHIDManagerRegisterInputReportCallback(manager, { context, result, sender, _, reportID, bytes, count in
            guard result == kIOReturnSuccess, count > 0,
                  count <= HIDHelperConstants.maxReportBytes,
                  reportID >= 1, reportID <= HIDHelperConstants.maxReportID,
                  let owner = Registration.active(context) else { return }
            let key = UInt(bitPattern: sender)
            // Only an explicitly classified legacy raw collection forwards
            // report bytes; unclassified/removed/structured/ignored suppress.
            guard case .forwardRawReport = owner.forwarding.routeReport(forKey: key) else { return }
            owner.onEvent?(.report(
                reportID: reportID,
                data: Data(bytes: bytes, count: count)
            ))
        }, context)
        IOHIDManagerRegisterInputValueCallback(manager, { context, result, sender, value in
            guard result == kIOReturnSuccess,
                  let owner = Registration.active(context) else { return }
            let key = UInt(bitPattern: sender)
            // Only an explicitly classified structured collection forwards
            // element usage values; raw/unclassified/removed/ignored suppress.
            guard case .forwardInputValue = owner.forwarding.routeInputValue(forKey: key) else { return }
            let element = IOHIDValueGetElement(value)
            let usagePage = UInt32(truncatingIfNeeded: IOHIDElementGetUsagePage(element))
            let usage = UInt32(truncatingIfNeeded: IOHIDElementGetUsage(element))
            guard usagePage >= 1, usagePage <= HIDHelperConstants.maxUsagePage,
                  usage >= 1, usage <= HIDHelperConstants.maxUsage else { return }
            let integer = IOHIDValueGetIntegerValue(value)
            guard integer >= Int(Int32.min), integer <= Int(Int32.max) else { return }
            owner.onEvent?(.input(usagePage: usagePage, usage: usage, value: Int32(integer)))
        }, context)

        let options = IOOptionBits(kIOHIDOptionsTypeSeizeDevice)
        let result = IOHIDManagerOpen(manager, options)
        let classified = HIDHelperManagerOpenResult.classify(result)
        guard case .success = classified else {
            withExtendedLifetime(next) {
                _ = IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
            }
            return classified
        }
        registration = next
        collections.reset()
        forwarding.reset()
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        return .success
    }

    func stop() {
        guard let previous = registration else { return }
        registration = nil
        collections.reset()
        forwarding.reset()
        let manager = previous.manager
        withExtendedLifetime(previous) {
            IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
            _ = IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        }
    }

    private func matched(_ device: IOHIDDevice, result: IOReturn) {
        guard result == kIOReturnSuccess else {
            if case .failure(let failure) = HIDHelperManagerOpenResult.classify(result) {
                onEvent?(.matchFailed(failure))
            }
            return
        }
        let key = UInt(bitPattern: Unmanaged.passUnretained(device).toOpaque())
        forwarding.set(classify(device), forKey: key)
        switch collections.matched(device) {
        case .captured:
            onEvent?(.deviceConnected)
        case .none, .topologyChanged, .disconnected:
            break
        }
    }

    private func removed(_ device: IOHIDDevice) {
        let key = UInt(bitPattern: Unmanaged.passUnretained(device).toOpaque())
        forwarding.remove(key: key)
        switch collections.removed(device) {
        case .topologyChanged:
            onEvent?(.topologyChanged)
        case .disconnected:
            onEvent?(.deviceDisconnected)
        case .none, .captured:
            break
        }
    }

    private func classify(_ device: IOHIDDevice) -> HIDHelperInputPath {
        let primaryPage = (IOHIDDeviceGetProperty(device, kIOHIDPrimaryUsagePageKey as CFString) as? NSNumber)?.intValue
        let elements = inputElements(device)
        return HIDHelperInputSurface.inputPath(primaryUsagePage: primaryPage, elements: elements)
    }

    private func inputElements(_ device: IOHIDDevice) -> [HIDHelperInputSurface.Element] {
        guard let elements = IOHIDDeviceCopyMatchingElements(device, nil, 0) else { return [] }
        var result: [HIDHelperInputSurface.Element] = []
        let count = CFArrayGetCount(elements)
        guard count > 16_384 else { return [] }
        for index in 0..<count {
            guard let pointer = CFArrayGetValueAtIndex(elements, index) else { continue }
            let element = Unmanaged<IOHIDElement>.fromOpaque(pointer).takeUnretainedValue()
            switch IOHIDElementGetType(element) {
            case kIOHIDElementTypeInput_Misc, kIOHIDElementTypeInput_Button,
                 kIOHIDElementTypeInput_Axis, kIOHIDElementTypeInput_ScanCodes:
                result.append(HIDHelperInputSurface.Element(
                    usagePage: Int(IOHIDElementGetUsagePage(element)),
                    usage: Int(IOHIDElementGetUsage(element))
                ))
            default:
                continue
            }
        }
        return result
    }
}
