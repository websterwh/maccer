import XCTest
@testable import MaccerCore

final class HIDAuxiliaryEngineTests: XCTestCase {
    func testDescriptorClassificationRejectsUnrepresentableAndVendorInput() {
        func classify(_ page: UInt32, _ usage: UInt32, _ relative: Bool = false,
                      _ lo: Int64 = 0, _ hi: Int64 = 1) -> HIDReportRoute {
            HIDReportRoute.classify(page: page, usage: usage, relative: relative, minimum: lo, maximum: hi)
        }
        XCTAssertEqual(classify(7, 4), .keyboard)
        XCTAssertEqual(classify(12, 0xe9), .consumer)
        XCTAssertEqual(classify(1, 0x82), .system)
        XCTAssertEqual(classify(9, 32), .button)
        XCTAssertEqual(classify(1, 0x30, true, -127, 127), .x)
        XCTAssertEqual(classify(12, 0x238, true, -127, 127), .pan)
        XCTAssertEqual(classify(1, 0x30), .unsupported)
        XCTAssertEqual(classify(1, 0x30, true, -32767, 32767), .unsupported)
        XCTAssertEqual(classify(12, 769), .unsupported)
        XCTAssertEqual(classify(0xff, 3, false, 0, 255), .unsupported)
        XCTAssertEqual(classify(0xffff, 1, false, 0, 255), .unsupported)
    }
    func testSharedButtonsAndMotion() {
        var engine = HIDAuxiliaryEngine()
        XCTAssertEqual(engine.process(route: .button, device: 1, usage: 1, value: 1), [.pointer(.init(buttons: 1))])
        XCTAssertEqual(engine.process(route: .button, device: 2, usage: 1, value: 1), [])
        XCTAssertEqual(engine.process(route: .x, device: 1, usage: 0x30, value: -8), [.pointer(.init(buttons: 1, x: -8))])
        XCTAssertEqual(engine.process(route: .wheel, device: 1, usage: 0x38, value: 2), [.pointer(.init(buttons: 1, wheel: 2))])
        XCTAssertEqual(engine.removeDevice(1), [])
        XCTAssertEqual(engine.removeDevice(2), [.pointer(.init())])
    }
    func testIndependentConsumerAndSystemState() {
        var e = HIDAuxiliaryEngine()
        XCTAssertEqual(e.process(route: .consumer, device: 1, usage: 0xe9, value: 1), [.consumer([0xe9])])
        XCTAssertEqual(e.process(route: .consumer, device: 2, usage: 0xe9, value: 1), [])
        XCTAssertEqual(e.process(route: .system, device: 1, usage: 0x82, value: 1), [.system([0x82])])
        XCTAssertEqual(e.removeDevice(1), [.system([])])
        XCTAssertEqual(e.removeDevice(2), [.consumer([])])
    }
    func testOverflowAndInvalidValuesFailClosed() {
        var e = HIDAuxiliaryEngine()
        for usage in UInt16(1)...32 {
            _ = e.process(route: .consumer, device: 1, usage: usage, value: 1)
        }
        XCTAssertTrue(e.process(route: .consumer, device: 1, usage: 33, value: 1).isEmpty)
        XCTAssertTrue(e.failed)
        var f = HIDAuxiliaryEngine()
        XCTAssertTrue(f.process(route: .button, device: 1, usage: 33, value: 1).isEmpty)
        XCTAssertTrue(f.failed)
    }
}
