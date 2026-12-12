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
        // Releasing the required modifier ends the synthetic key hold before
        // changing modifiers; otherwise autorepeat could insert plain text.
        XCTAssertEqual(e.process(usage: 228, down: false, context: browser), [.init(modifiers: 8), .init()])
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

    func testOneShotShortcutReleasesAndNeverRepeats() {
        var r = rule()
        r.actions[0].repeats = false
        var e = HIDKeyboardEngine(rules: [r])
        _ = e.process(usage: 224, down: true, context: browser)
        XCTAssertEqual(e.process(usage: 4, down: true, context: browser),
                       [.init(modifiers: 8), .init(modifiers: 8, keys: [4]), .init(modifiers: 8), .init(modifiers: 1)])
        XCTAssertTrue(e.process(usage: 4, down: true, context: browser).isEmpty)
        XCTAssertTrue(e.process(usage: 4, down: false, context: browser).isEmpty)
        XCTAssertEqual(e.process(usage: 224, down: false, context: browser), [.init()])
    }

    func testSequenceAndStatefulRules() {
        var first = rule()
        first.actions = [Action(stroke: Stroke(code: 8, modifiers: Modifiers.command)),
                         Action(kind: "variable", value: "1", name: "cut")]
        var second = RemapRule(title: "Move", input: Stroke(code: 9, modifiers: Modifiers.control),
                               actions: [Action(stroke: Stroke(code: 9, modifiers: Modifiers.command | Modifiers.option)),
                                         Action(kind: "variable", value: "0", name: "cut")])
        second.conditions = [Condition(type: "variable_if", name: "cut", value: "1")]
        let fallback = RemapRule(title: "Paste", input: second.input, actions: [Action(stroke: Stroke(code: 9, modifiers: Modifiers.command))])
        var e = HIDKeyboardEngine(rules: [first, second, fallback])
        _ = e.process(usage: 224, down: true, context: browser)
        XCTAssertEqual(e.process(usage: 4, down: true, context: browser),
                       [.init(modifiers: 8), .init(modifiers: 8, keys: [6]), .init(modifiers: 8), .init(modifiers: 1)])
        _ = e.process(usage: 4, down: false, context: browser)
        XCTAssertEqual(e.process(usage: 25, down: true, context: browser),
                       [.init(modifiers: 12), .init(modifiers: 12, keys: [25]), .init(modifiers: 12), .init(modifiers: 1)])
        _ = e.process(usage: 25, down: false, context: browser)
        XCTAssertEqual(e.process(usage: 25, down: true, context: browser),
                       [.init(modifiers: 8), .init(modifiers: 8, keys: [25])])
    }

    func testSequenceCollisionPreservesHeldPhysicalInput() {
        let r = RemapRule(title: "One shot", input: Stroke(code: 0),
                          actions: [Action(stroke: Stroke(code: 11), repeats: false)])
        var e = HIDKeyboardEngine(rules: [r])
        _ = e.process(usage: 5, down: true, context: browser)
        XCTAssertEqual(e.process(usage: 4, down: true, context: browser), [.init(keys: [4, 5])])
        XCTAssertEqual(e.process(usage: 4, down: false, context: browser), [.init(keys: [5])])
        XCTAssertEqual(e.process(usage: 5, down: false, context: browser), [.init()])
    }

    func testCompatibleOneShotWhileOtherDeviceHoldsKey() {
        let r = RemapRule(title: "One shot", input: Stroke(code: 0),
                          actions: [Action(stroke: Stroke(code: 11), repeats: false)])
        var e = HIDKeyboardEngine(rules: [r])
        XCTAssertEqual(e.process(usage: 6, down: true, context: browser, device: 1), [.init(keys: [6])])
        XCTAssertEqual(e.process(usage: 4, down: true, context: browser, device: 2),
                       [.init(keys: [5, 6]), .init(keys: [6])])
        XCTAssertTrue(e.process(usage: 4, down: false, context: browser, device: 2).isEmpty)
        XCTAssertEqual(e.process(usage: 6, down: false, context: browser, device: 1), [.init()])
    }

    func testUnsupportedMixedSequenceDoesNotPartiallyExecute() {
        var r = rule()
        r.actions.append(Action(kind: "shell", value: "never execute"))
        XCTAssertFalse(HIDKeyboardEngine.supports(r))
        var e = HIDKeyboardEngine(rules: [r])
        _ = e.process(usage: 224, down: true, context: browser)
        XCTAssertEqual(e.process(usage: 4, down: true, context: browser), [.init(modifiers: 1, keys: [4])])
    }

    func testDifferentModifierChordsReleaseOldSyntheticHoldFirst() {
        let first = rule()
        var second = RemapRule(title: "Ctrl+B", input: Stroke(code: 11, modifiers: Modifiers.control),
                               actions: [Action(stroke: Stroke(code: 11, modifiers: Modifiers.option))])
        second.optional = Modifiers.caps
        var e = HIDKeyboardEngine(rules: [first, second])
        _ = e.process(usage: 224, down: true, context: browser, device: 1)
        _ = e.process(usage: 4, down: true, context: browser, device: 1)
        let reports = e.process(usage: 5, down: true, context: browser, device: 2)
        XCTAssertEqual(reports.first, .init(modifiers: 8))
        XCTAssertEqual(reports.last, .init(modifiers: 4, keys: [5]))
        XCTAssertTrue(reports.allSatisfy { !$0.keys.contains(4) })
        XCTAssertTrue(e.process(usage: 4, down: true, context: browser, device: 1).isEmpty)
        XCTAssertTrue(e.process(usage: 4, down: false, context: browser, device: 1).isEmpty)
        _ = e.process(usage: 5, down: false, context: browser, device: 2)
        XCTAssertEqual(e.process(usage: 224, down: false, context: browser, device: 1), [.init()])
    }

    func testPhysicalHeldKeyIsNotRetargetedByNewRemap() {
        var e = HIDKeyboardEngine(rules: [rule()])
        _ = e.process(usage: 224, down: true, context: browser)
        _ = e.process(usage: 5, down: true, context: browser)
        XCTAssertEqual(e.process(usage: 4, down: true, context: browser), [.init(modifiers: 1, keys: [4, 5])])
        _ = e.process(usage: 4, down: false, context: browser)
        _ = e.process(usage: 5, down: false, context: browser)
        XCTAssertEqual(e.process(usage: 224, down: false, context: browser), [.init()])
    }

    func testRemovingOtherDeviceEndsDependentSyntheticHold() {
        var e = HIDKeyboardEngine(rules: [rule()])
        _ = e.process(usage: 224, down: true, context: browser, device: 1)
        _ = e.process(usage: 4, down: true, context: browser, device: 2)
        XCTAssertEqual(e.removeDevice(1), [.init(modifiers: 8), .init()])
        XCTAssertTrue(e.process(usage: 4, down: false, context: browser, device: 2).isEmpty)
    }

    func testVirtualFnHoldAndModifierReleaseOrder() {
        let r = RemapRule(title: "Tile", input: Stroke(code: 123, modifiers: Modifiers.command),
                          actions: [Action(stroke: Stroke(code: 123, modifiers: Modifiers.fn | Modifiers.control))])
        XCTAssertTrue(HIDKeyboardEngine.supports(r))
        var e = HIDKeyboardEngine(rules: [r])
        XCTAssertEqual(e.process(usage: 227, down: true, context: browser), [.init(modifiers: 8)])
        XCTAssertEqual(e.process(usage: 80, down: true, context: browser),
                       [.init(modifiers: 1, fn: true), .init(modifiers: 1, keys: [80], fn: true)])
        XCTAssertEqual(e.process(usage: 227, down: false, context: browser), [.init(modifiers: 1, fn: true), .init()])
        XCTAssertEqual(e.process(usage: 80, down: false, context: browser), [])
        XCTAssertEqual(e.currentReport, .init())
    }

    func testFnOneShotAndDeviceRemoval() {
        var r = RemapRule(title: "Desktop", input: Stroke(code: 2, modifiers: Modifiers.command),
                          actions: [Action(stroke: Stroke(code: 103, modifiers: Modifiers.fn), repeats: false)])
        var e = HIDKeyboardEngine(rules: [r])
        _ = e.process(usage: 227, down: true, context: browser, device: 1)
        XCTAssertEqual(e.process(usage: 7, down: true, context: browser, device: 2),
                       [.init(fn: true), .init(keys: [68], fn: true), .init(fn: true), .init(modifiers: 8)])
        XCTAssertEqual(e.removeDevice(1), [.init()])
        XCTAssertEqual(e.removeDevice(2), [])
        r.actions[0].repeats = true
        e = HIDKeyboardEngine(rules: [r])
        _ = e.process(usage: 227, down: true, context: browser, device: 1)
        _ = e.process(usage: 7, down: true, context: browser, device: 2)
        XCTAssertEqual(e.removeDevice(2), [.init(fn: true), .init(modifiers: 8)])
        XCTAssertEqual(e.removeDevice(1), [.init()])
        // Unknown physical vendor Fn input must not be treated as a standard modifier.
        r.input.modifiers = Modifiers.fn
        XCTAssertFalse(HIDKeyboardEngine.supports(r))
    }
}
