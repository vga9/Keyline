import Foundation
import XCTest
@testable import KeylineInput

final class RemoteBatteryLevelTests: XCTestCase {
    func testEveryBatteryServiceValue() {
        for value in UInt8.min...UInt8.max {
            let level = RemoteBatteryLevel(data: Data([value]))
            if value <= 100 {
                XCTAssertEqual(level?.percent, Int(value))
            } else {
                XCTAssertNil(level, "Reserved value must not become a false percentage")
            }
        }
    }

    func testMalformedAndSlicedData() {
        XCTAssertNil(RemoteBatteryLevel(data: Data()))
        XCTAssertNil(RemoteBatteryLevel(data: Data([50, 0])))
        XCTAssertEqual(RemoteBatteryLevel(data: Data([255, 67]).dropFirst())?.percent, 67)
    }

    func testDisplaySymbolsFollowRealPercentage() {
        let cases: [(UInt8, String)] = [(0, "battery.0percent"), (12, "battery.0percent"),
            (13, "battery.25percent"), (37, "battery.25percent"), (38, "battery.50percent"),
            (62, "battery.50percent"), (63, "battery.75percent"), (87, "battery.75percent"),
            (88, "battery.100percent"), (100, "battery.100percent")]
        for (percent, symbol) in cases {
            XCTAssertEqual(RemoteBatteryLevel(data: Data([percent]))?.symbolName, symbol)
        }
    }
}
