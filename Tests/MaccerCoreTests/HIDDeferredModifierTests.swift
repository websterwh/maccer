import XCTest
@testable import MaccerCore

final class HIDDeferredModifierTests: XCTestCase {
    private let browser = HIDApplicationContext(bundle: "org.mozilla.firefox")
    private let remote = HIDApplicationContext(bundle: "com.microsoft.rdc")

    private func rule(_ code: UInt16 = 55) -> RemapRule {
        var r = RemapRule(title: "Spotlight", input: Stroke(code: code),
                          actions: [Action(stroke: Stroke(code: code), lazy: true)])
        r.alone = [Action(stroke: Stroke(code: 49, modifiers: Modifiers.command), repeats: false)]
        r.aloneTimeout = 0.25
        r.conditions = [Condition(type: "frontmost_application_unless", bundles: ["^com[.]microsoft[.]rdc$"])]
        return r
    }

    func testBothWindowsKeysTapAndRelease() {
        for (code, usage) in [(UInt16(55), UInt16(227)), (54, 231)] {
            XCTAssertTrue(HIDKeyboardEngine.supports(rule(code)))
            var e = HIDKeyboardEngine(rules: [rule(code)])
            XCTAssertEqual(e.process(usage: usage, down: true, context: browser, now: 1), [])
            XCTAssertEqual(e.process(usage: usage, down: true, context: browser, now: 1.1), [])
            XCTAssertEqual(e.process(usage: usage, down: false, context: browser, now: 1.2),
                           [.init(modifiers: 8), .init(modifiers: 8, keys: [44]), .init(modifiers: 8), .init()])
            XCTAssertEqual(e.currentReport, .init())
        }
    }

    func testChordAcrossDevicesPreservesModifierSide() {
        var e = HIDKeyboardEngine(rules: [rule(54)])
        XCTAssertEqual(e.process(usage: 231, down: true, context: browser, device: 1, now: 1), [])
        XCTAssertEqual(e.process(usage: 4, down: true, context: browser, device: 2, now: 1.1),
                       [.init(modifiers: 128), .init(modifiers: 128, keys: [4])])
        XCTAssertEqual(e.process(usage: 4, down: false, context: browser, device: 2, now: 1.2), [.init(modifiers: 128)])
        XCTAssertEqual(e.process(usage: 231, down: false, context: browser, device: 1, now: 1.21), [.init()])
    }

    func testTimeoutAndContextCancellationNeverOpenSpotlight() {
        var e = HIDKeyboardEngine(rules: [rule()])
        _ = e.process(usage: 227, down: true, context: browser, now: 1)
        XCTAssertEqual(e.advance(context: browser, now: 1.3), [])
        XCTAssertEqual(e.process(usage: 227, down: false, context: browser, now: 1.4), [.init(modifiers: 8), .init()])
        _ = e.process(usage: 227, down: true, context: browser, now: 2)
        XCTAssertEqual(e.advance(context: remote, now: 2.01), [.init(modifiers: 8)])
        XCTAssertEqual(e.advance(context: browser, now: 2.02), [])
        XCTAssertEqual(e.process(usage: 227, down: false, context: browser, now: 2.03), [.init()])
        XCTAssertEqual(e.process(usage: 227, down: true, context: remote, now: 3), [.init(modifiers: 8)])
        XCTAssertEqual(e.process(usage: 227, down: false, context: remote, now: 3.1), [.init()])
    }

    func testDuplicateModifierOwnersAndDisconnect() {
        var e = HIDKeyboardEngine(rules: [rule()])
        _ = e.process(usage: 227, down: true, context: browser, device: 1, now: 1)
        XCTAssertEqual(e.process(usage: 227, down: true, context: browser, device: 2, now: 1.01), [.init(modifiers: 8)])
        XCTAssertEqual(e.process(usage: 227, down: false, context: browser, device: 1, now: 1.02), [])
        XCTAssertEqual(e.removeDevice(2), [.init()])
        _ = e.process(usage: 227, down: true, context: browser, device: 1, now: 2)
        XCTAssertEqual(e.removeDevice(1), [])
        XCTAssertEqual(e.currentReport, .init())
        XCTAssertEqual(e.process(usage: 227, down: false, context: browser, device: 1, now: 2.01), [])
    }

    func testPointerChordAndNeutralRelease() {
        var r = HIDInputRouter(rules: [rule()])
        XCTAssertEqual(r.process(route: .keyboard, device: 1, usage: 227, value: 1, context: browser, now: 1), [])
        let press = r.process(route: .button, device: 2, usage: 1, value: 1, context: browser, now: 1.1)
        XCTAssertEqual(press.first, .keyboard(.init(modifiers: 8)))
        XCTAssertEqual(press.count, 2)
        XCTAssertEqual(r.process(route: .keyboard, device: 1, usage: 227, value: 0, context: browser, now: 1.2), [.keyboard(.init())])
        XCTAssertEqual(r.process(route: .button, device: 2, usage: 1, value: 0, context: browser, now: 1.21).count, 1)
        XCTAssertFalse(r.failed)
    }

    func testUnsupportedPriorityAndStress() {
        var unsupported = rule()
        unsupported.conditions = [Condition(type: "focused_nontext")]
        XCTAssertFalse(HIDKeyboardEngine.supports(unsupported))
        var e = HIDKeyboardEngine(rules: [unsupported, rule()])
        XCTAssertEqual(e.process(usage: 227, down: true, context: browser, now: 1), [.init(modifiers: 8)])
        XCTAssertEqual(e.process(usage: 227, down: false, context: browser, now: 1.1), [.init()])
        e = HIDKeyboardEngine(rules: [rule(), rule(54)])
        for i in 0..<4000 {
            let t = Double(i)
            let u: UInt16 = i % 2 == 0 ? 227 : 231
            _ = e.process(usage: u, down: true, context: browser, device: 1, now: t)
            switch i % 4 {
            case 0: _ = e.process(usage: u, down: false, context: browser, device: 1, now: t + 0.1)
            case 1: _ = e.removeDevice(1)
            case 2: _ = e.advance(context: nil, now: t + 0.1); _ = e.process(usage: u, down: false, context: browser, device: 1, now: t + 0.2)
            default: _ = e.process(usage: u, down: false, context: browser, device: 1, now: t + 0.5)
            }
            XCTAssertEqual(e.currentReport, .init())
        }
    }
}
