import Foundation

/// Per-collection input format decision. Legacy Consumer collections keep the
/// raw report path; keyboard-class (Generic Desktop/Keyboard page 0x07) and
/// collections exposing standard Consumer usages use element-level usage
/// values and suppress raw report interpretation to avoid misreading keyboard
/// bitmaps as Consumer index bytes or duplicating edges.
public struct HIDHelperInputSurface {
    public struct Element: Equatable {
        public let usagePage: Int
        public let usage: Int

        public init(usagePage: Int, usage: Int) {
            self.usagePage = usagePage
            self.usage = usage
        }
    }

    public static let keyboardPage = 0x07
    public static let consumerPage = 0x0C
    public static let genericDesktopPage = 0x01
    public static let standardConsumerAliases: Set<Int> = [
        0x30, 0x41, 0x42, 0x43, 0x44, 0x45, 0x80,
        0xCD, 0xE2, 0xE9, 0xEA, 0x223, 0x224
    ]

    /// Returns true when the collection should use legacy raw report
    /// forwarding; false selects bounded usage-value events (with raw reports
    /// suppressed for that collection).
    public static func prefersRawReports(primaryUsagePage: Int?, elements: [Element]) -> Bool {
        inputPath(primaryUsagePage: primaryUsagePage, elements: elements) == .raw
    }

    /// Explicit per-collection input forwarding decision:
    /// - `structured`: keyboard page / standard Consumer alias / Generic Desktop
    ///   system-control collection; only element usage values are forwarded.
    /// - `ignored`: Generic Desktop pointer/axis-only collection; both opaque
    ///   raw reports and axis values are suppressed (never interpreted as
    ///   Power/buttons and never forwarded as legacy Consumer index bytes).
    /// - `raw`: legacy G9N9N Consumer index report collection.
    public static func inputPath(primaryUsagePage: Int?, elements: [Element]) -> HIDHelperInputPath {
        if elements.contains(where: { $0.usagePage == keyboardPage }) { return .structured }
        if elements.contains(where: {
            $0.usagePage == consumerPage && standardConsumerAliases.contains($0.usage)
        }) { return .structured }
        if primaryUsagePage == genericDesktopPage {
            if elements.contains(where: {
                $0.usagePage == genericDesktopPage && (0x81...0x83).contains($0.usage)
            }) { return .structured }
            return .ignored
        }
        return .raw
    }
}

public enum HIDHelperInputPath: Equatable {
    case structured
    case raw
    case ignored
}

/// Mode-gated forwarding state used by the IOKit controller callbacks.
/// Only an explicitly classified `.raw` collection may forward raw reports and
/// only an explicitly classified `.structured` collection may forward element
/// values. An unclassified/matched-removed (`nil`) collection suppresses both
/// paths (and counts the drops) to avoid double forwarding during setup or
/// removal races.
public struct HIDHelperInputForwardingState {
    public enum Route: Equatable {
        case forwardRawReport
        case forwardInputValue
        case drop
    }

    private var paths: [UInt: HIDHelperInputPath] = [:]
    public private(set) var droppedUnclassifiedReportCount = 0
    public private(set) var droppedUnclassifiedValueCount = 0
    public private(set) var droppedIgnoredReportCount = 0
    public private(set) var droppedIgnoredValueCount = 0

    public init() {}

    public mutating func set(_ path: HIDHelperInputPath, forKey key: UInt) {
        paths[key] = path
    }

    public mutating func remove(key: UInt) {
        paths.removeValue(forKey: key)
    }

    public mutating func reset() {
        paths.removeAll()
    }

    public func path(forKey key: UInt) -> HIDHelperInputPath? {
        paths[key]
    }

    public mutating func routeReport(forKey key: UInt) -> Route {
        guard let path = paths[key] else {
            droppedUnclassifiedReportCount += 1
            return .drop
        }
        guard path == .raw else {
            if path == .ignored { droppedIgnoredReportCount += 1 }
            return .drop
        }
        return .forwardRawReport
    }

    public mutating func routeInputValue(forKey key: UInt) -> Route {
        guard let path = paths[key] else {
            droppedUnclassifiedValueCount += 1
            return .drop
        }
        guard path == .structured else {
            if path == .ignored { droppedIgnoredValueCount += 1 }
            return .drop
        }
        return .forwardInputValue
    }
}
