import XCTest
@testable import MaccerCore

final class HIDKeyboardEngineTests: XCTestCase {
    let browser = HIDApplicationContext(bundle: "org.mozilla.firefox")
    let kitty = HIDApplicationContext(bundle: "net.kovidgoyal.kitty")
    private func rule() -> RemapRule {
        var r = RemapRule(title: "Ctrl+A", input: Stroke(code: 0, modifiers: Modifiers.control),
                          actions: [Action(stroke: Stroke(code: 0, modifiers: Modifiers.command, sides: 8))])
        r.conditions = [Condition(type: "frontmost_application_unless", bundles: ["^net[.]kovidgoyal[.]kitty$"])]
        return r
    }
    func testBrowserAndTerminalContexts() {
        var e = HIDKeyboardEngine(rules: [rule()])
        XCTAssertEqual(e.process(usage: 224, down: true, context: browser), [.init(modifiers: 1)])
        XCTAssertEqual(e.process(usage: 4, down: true, context: browser), [.init(modifiers: 8), .init(modifiers: 8, keys: [4])])
        XCTAssertEqual(e.process(usage: 4, down: true, context: browser), [])
        XCTAssertEqual(e.process(usage: 4, down: false, context: kitty), [.init(modifiers: 8), .init(modifiers: 1)])
        XCTAssertEqual(e.process(usage: 4, down: true, context: kitty), [.init(modifiers: 1, keys: [4])])
        XCTAssertEqual(e.process(usage: 224, down: false, context: kitty), [.init(keys: [4])])
        XCTAssertEqual(e.process(usage: 4, down: false, context: kitty), [.init()])
    }
    func testModifierReleaseBeforeMappedKeyAndReset() {
        var e = HIDKeyboardEngine(rules: [rule()])
        _ = e.process(usage: 228, down: true, context: browser)
        XCTAssertEqual(e.process(usage: 4, down: true, context: browser), [.init(modifiers: 8), .init(modifiers: 8, keys: [4])])
        XCTAssertEqual(e.process(usage: 228, down: false, context: browser), [.init(keys: [4])])
        XCTAssertEqual(e.reset(), .init())
        XCTAssertTrue(e.process(usage: 4, down: false, context: browser).isEmpty)
    }
    func testUnsupportedFirstMatchAndMissingContextPassThrough() {
        var unsupported = rule()
        unsupported.actions = [Action(kind: "shell", value: "never execute")]
        var e = HIDKeyboardEngine(rules: [unsupported, rule()])
        _ = e.process(usage: 224, down: true, context: browser)
        XCTAssertEqual(e.process(usage: 4, down: true, context: browser), [.init(modifiers: 1, keys: [4])])
        _ = e.reset()
        e = HIDKeyboardEngine(rules: [rule()])
        _ = e.process(usage: 224, down: true, context: nil)
        XCTAssertEqual(e.process(usage: 4, down: true, context: nil), [.init(modifiers: 1, keys: [4])])
    }
    func testFocusGuardShadowsOnlyInMatchingApplication() {
        var guarded = rule()
        guarded.conditions = [Condition(type: "frontmost_application_if", bundles: ["^com[.]apple[.]finder$"]), Condition(type: "focused_nontext")]
        var e = HIDKeyboardEngine(rules: [guarded, rule()])
        _ = e.process(usage: 224, down: true, context: browser)
        XCTAssertEqual(e.process(usage: 4, down: true, context: browser), [.init(modifiers: 8), .init(modifiers: 8, keys: [4])])
        _ = e.process(usage: 4, down: false, context: browser)
        XCTAssertEqual(e.process(usage: 4, down: true, context: .init(bundle: "com.apple.finder")), [.init(modifiers: 1, keys: [4])])
    }
    func testUnknownUsageAndDuplicateOutputRemainHeld() {
        let a = RemapRule(title: "A to B", input: Stroke(code: 0), actions: [Action(stroke: Stroke(code: 11))])
        var e = HIDKeyboardEngine(rules: [a])
        XCTAssertEqual(e.process(usage: 4, down: true, context: browser), [.init(keys: [5])])
        XCTAssertEqual(e.process(usage: 5, down: true, context: browser), [])
        XCTAssertEqual(e.process(usage: 4, down: false, context: browser), [])
        XCTAssertEqual(e.process(usage: 5, down: false, context: browser), [.init()])
        XCTAssertEqual(e.process(usage: 100, down: true, context: browser), [.init(keys: [100])])
        XCTAssertEqual(e.process(usage: 100, down: false, context: browser), [.init()])
    }
    func testCapsAndCapacityFailSafe() {
        var e = HIDKeyboardEngine(rules: [rule()])
        let capsBrowser = HIDApplicationContext(bundle: browser.bundle, capsLock: true)
        _ = e.process(usage: 224, down: true, context: capsBrowser)
        XCTAssertEqual(e.process(usage: 4, down: true, context: capsBrowser), [.init(modifiers: 1, keys: [4])])
        _ = e.reset()
        for u in UInt16(4)...35 { _ = e.process(usage: u, down: true, context: nil) }
        _ = e.process(usage: 36, down: true, context: nil)
        XCTAssertTrue(e.capacityExceeded)
        XCTAssertEqual(e.reset(), .init())
        XCTAssertFalse(e.capacityExceeded)
    }
    func testKeyboardPageMappingAndModifierSides() {
        XCTAssertEqual(HIDKeyboardUsage.macCode(76), 117)
        XCTAssertEqual(HIDKeyboardUsage.usage(117), 76)
        XCTAssertEqual(HIDKeyboardUsage.usage(123), 80)
        XCTAssertEqual(HIDKeyboardUsage.flags(0x11), Modifiers.control | 1 | 0x2000)
        XCTAssertEqual(HIDKeyboardUsage.bits(Modifiers.control, preferring: 0x10), 0x10)
    }

    func testMultipleDeviceModifierOwnershipAndRemoval() {
        var e = HIDKeyboardEngine(rules: [rule()])
        XCTAssertEqual(e.process(usage: 224, down: true, context: browser, device: 1), [.init(modifiers: 1)])
        XCTAssertTrue(e.process(usage: 224, down: true, context: browser, device: 2).isEmpty)
        XCTAssertTrue(e.process(usage: 224, down: false, context: browser, device: 1).isEmpty)
        XCTAssertEqual(e.process(usage: 4, down: true, context: browser, device: 1), [.init(modifiers: 8), .init(modifiers: 8, keys: [4])])
        XCTAssertEqual(e.removeDevice(1), [.init(modifiers: 8), .init(modifiers: 1)])
        XCTAssertEqual(e.removeDevice(2), [.init()])
    }

    func testIdenticalKeysOnDifferentDevices() {
        var e = HIDKeyboardEngine(rules: [])
        XCTAssertEqual(e.process(usage: 4, down: true, context: browser, device: 1), [.init(keys: [4])])
        XCTAssertTrue(e.process(usage: 4, down: true, context: browser, device: 2).isEmpty)
        XCTAssertTrue(e.removeDevice(1).isEmpty)
        XCTAssertEqual(e.process(usage: 4, down: false, context: browser, device: 2), [.init()])
    }

    func testProtectedApplicationsUsePhysicalInput() {
        var e = HIDKeyboardEngine(rules: [rule()])
        let settings = HIDApplicationContext(bundle: "com.apple.systempreferences")
        _ = e.process(usage: 224, down: true, context: settings)
        XCTAssertEqual(e.process(usage: 4, down: true, context: settings), [.init(modifiers: 1, keys: [4])])
    }
}
