import XCTest
@testable import MaccerCore

final class HIDInputRouterTests: XCTestCase {
    let app = HIDApplicationContext(bundle: "org.mozilla.firefox")
    let terminal = HIDApplicationContext(bundle: "net.kovidgoyal.kitty")
    private var rule: RemapRule {
        var r = RemapRule(title: "Ctrl-click", input: Stroke(kind: "mouse", modifiers: Modifiers.control),
                          actions: [Action(stroke: Stroke(kind: "mouse", modifiers: Modifiers.command))])
        r.conditions = [Condition(type: "frontmost_application_if", bundles: ["^org[.]mozilla[.]firefox$"])]
        return r
    }
    func testMappedPointerDragAndReleaseOrdering() {
        var e = HIDInputRouter(rules: [rule])
        XCTAssertEqual(e.process(route: .keyboard, device: 1, usage: 224, value: 1, context: app), [.keyboard(.init(modifiers: 1))])
        XCTAssertEqual(e.process(route: .button, device: 2, usage: 1, value: 1, context: app),
                       [.keyboard(.init(modifiers: 8)), .auxiliary(.pointer(.init(buttons: 1)))])
        XCTAssertEqual(e.process(route: .x, device: 2, usage: 0x30, value: 5, context: app),
                       [.auxiliary(.pointer(.init(buttons: 1, x: 5)))])
        XCTAssertEqual(e.process(route: .button, device: 2, usage: 1, value: 0, context: terminal),
                       [.auxiliary(.pointer(.init())), .keyboard(.init(modifiers: 1))])
        XCTAssertEqual(e.process(route: .keyboard, device: 1, usage: 224, value: 0, context: terminal), [.keyboard(.init())])
    }
    func testKeyboardInterruptReleasesButtonBeforeChangingModifiers() {
        var e = HIDInputRouter(rules: [rule])
        _ = e.process(route: .keyboard, device: 1, usage: 224, value: 1, context: app)
        _ = e.process(route: .button, device: 2, usage: 1, value: 1, context: app)
        XCTAssertEqual(e.process(route: .keyboard, device: 1, usage: 224, value: 0, context: app),
                       [.auxiliary(.pointer(.init())), .keyboard(.init(modifiers: 1)), .keyboard(.init())])
        XCTAssertTrue(e.process(route: .button, device: 2, usage: 1, value: 0, context: app).isEmpty)
    }
    func testApplicationAndHeldKeySafety() {
        var e = HIDInputRouter(rules: [rule])
        _ = e.process(route: .keyboard, device: 1, usage: 224, value: 1, context: terminal)
        XCTAssertEqual(e.process(route: .button, device: 2, usage: 1, value: 1, context: terminal),
                       [.auxiliary(.pointer(.init(buttons: 1)))])
        _ = e.process(route: .button, device: 2, usage: 1, value: 0, context: terminal)
        _ = e.process(route: .keyboard, device: 1, usage: 4, value: 1, context: app)
        XCTAssertEqual(e.process(route: .button, device: 2, usage: 1, value: 1, context: app),
                       [.auxiliary(.pointer(.init(buttons: 1)))])
    }
    func testDeviceRemovalReleasesMappedButtonAndModifier() {
        var e = HIDInputRouter(rules: [rule])
        _ = e.process(route: .keyboard, device: 1, usage: 224, value: 1, context: app)
        _ = e.process(route: .button, device: 2, usage: 1, value: 1, context: app)
        XCTAssertEqual(e.removeDevice(1),
                       [.auxiliary(.pointer(.init())), .keyboard(.init(modifiers: 1)), .keyboard(.init())])
        XCTAssertTrue(e.process(route: .button, device: 2, usage: 1, value: 0, context: app).isEmpty)
    }
    func testUnsupportedHigherPriorityDoesNotFallThrough() {
        var unsupported = rule
        unsupported.conditions.append(Condition(type: "focused_nontext"))
        var e = HIDInputRouter(rules: [unsupported, rule])
        _ = e.process(route: .keyboard, device: 1, usage: 224, value: 1, context: app)
        XCTAssertEqual(e.process(route: .button, device: 2, usage: 1, value: 1, context: app),
                       [.auxiliary(.pointer(.init(buttons: 1)))])
    }

    func testAuthorizedScopeFallbackAndRulePrecedence() throws {
        let scope = ApplicationScope(systemWide: false, identifiers: [terminal.bundle])
        let data = try HIDScopeSnapshot.encode(scope)
        XCTAssertEqual(try HIDScopeSnapshot.decode(data).identifiers, scope.identifiers)
        XCTAssertThrowsError(try HIDScopeSnapshot.decode(data + Data(" ".utf8)))
        XCTAssertThrowsError(try HIDScopeSnapshot.decode(Data(#"{"identifiers":["a","a"],"systemWide":true}"#.utf8)))
        var router = HIDInputRouter(rules: [rule], scope: scope)
        _ = router.process(route: .keyboard, device: 1, usage: 224, value: 1, context: terminal)
        XCTAssertFalse(router.requiresFreshMotionContext)
        XCTAssertEqual(router.process(route: .button, device: 2, usage: 1, value: 1, context: terminal),
                       [.keyboard(.init(modifiers: 8)), .auxiliary(.pointer(.init(buttons: 1)))])
        XCTAssertTrue(router.requiresFreshMotionContext)
        _ = router.process(route: .button, device: 2, usage: 1, value: 0, context: terminal)
        XCTAssertFalse(router.requiresFreshMotionContext)
        var unsupported = rule
        unsupported.conditions += [Condition(type: "focused_nontext")]
        router = HIDInputRouter(rules: [unsupported, rule], scope: .init(systemWide: true, identifiers: []))
        _ = router.process(route: .keyboard, device: 1, usage: 224, value: 1, context: app)
        XCTAssertEqual(router.process(route: .button, device: 2, usage: 1, value: 1, context: app),
                       [.auxiliary(.pointer(.init(buttons: 1)))])
    }

    func testProcessReplacementReleasesSyntheticHold() {
        let r = RemapRule(title: "Ctrl+A", input: Stroke(code: 0, modifiers: Modifiers.control),
                          actions: [Action(stroke: Stroke(code: 0, modifiers: Modifiers.command))])
        let original = HIDApplicationContext(bundle: app.bundle, processID: 1)
        let restarted = HIDApplicationContext(bundle: app.bundle, processID: 2)
        var router = HIDInputRouter(rules: [r])
        _ = router.process(route: .keyboard, device: 1, usage: 224, value: 1, context: original)
        _ = router.process(route: .keyboard, device: 1, usage: 4, value: 1, context: original)
        XCTAssertTrue(router.requiresFreshMotionContext)
        XCTAssertEqual(router.advance(context: restarted), [.keyboard(.init(modifiers: 8)), .keyboard(.init(modifiers: 1))])
        XCTAssertFalse(router.requiresFreshMotionContext)
        XCTAssertTrue(router.process(route: .keyboard, device: 1, usage: 4, value: 0, context: restarted).isEmpty)
        XCTAssertEqual(router.removeDevice(1), [.keyboard(.init())])
    }

    func testDuplicateKeyboardAndButtonReportsDoNotInterruptMappedDrag() {
        var router = HIDInputRouter(rules: [rule])
        _ = router.process(route: .keyboard, device: 1, usage: 224, value: 1, context: app)
        _ = router.process(route: .button, device: 2, usage: 1, value: 1, context: app)
        XCTAssertTrue(router.process(route: .keyboard, device: 1, usage: 224, value: 1, context: app).isEmpty)
        XCTAssertTrue(router.process(route: .keyboard, device: 3, usage: 4, value: 0, context: app).isEmpty)
        XCTAssertTrue(router.process(route: .button, device: 2, usage: 1, value: 1, context: app).isEmpty)
        XCTAssertTrue(router.process(route: .button, device: 3, usage: 2, value: 0, context: app).isEmpty)
        XCTAssertEqual(router.process(route: .x, device: 2, usage: 0x30, value: 7, context: app),
                       [.auxiliary(.pointer(.init(buttons: 1, x: 7)))])
        XCTAssertEqual(router.process(route: .button, device: 2, usage: 1, value: 0, context: app),
                       [.auxiliary(.pointer(.init())), .keyboard(.init(modifiers: 1))])
        XCTAssertEqual(router.process(route: .keyboard, device: 1, usage: 224, value: 0, context: app), [.keyboard(.init())])
    }

    func testSameFlagsKeyboardMappingSurvivesIndependentRawPointerHold() {
        let changeKey = RemapRule(title: "Backspace to Delete", input: Stroke(code: 51),
                                  actions: [Action(stroke: Stroke(code: 117))])
        let changeFlags = RemapRule(title: "Ctrl+A", input: Stroke(code: 0, modifiers: Modifiers.control),
                                    actions: [Action(stroke: Stroke(code: 0, modifiers: Modifiers.command))])
        var router = HIDInputRouter(rules: [changeKey, changeFlags])
        XCTAssertEqual(router.process(route: .keyboard, device: 1, usage: 42, value: 1, context: app),
                       [.keyboard(.init(keys: [76]))])
        XCTAssertEqual(router.process(route: .button, device: 2, usage: 1, value: 1, context: app),
                       [.auxiliary(.pointer(.init(buttons: 1)))])
        XCTAssertEqual(router.process(route: .keyboard, device: 1, usage: 42, value: 0, context: app),
                       [.keyboard(.init())])
        XCTAssertEqual(router.process(route: .keyboard, device: 1, usage: 42, value: 1, context: app),
                       [.keyboard(.init(keys: [76]))])
        XCTAssertEqual(router.process(route: .keyboard, device: 1, usage: 42, value: 0, context: app),
                       [.keyboard(.init())])
        _ = router.process(route: .keyboard, device: 1, usage: 224, value: 1, context: app)
        XCTAssertEqual(router.process(route: .keyboard, device: 1, usage: 4, value: 1, context: app),
                       [.keyboard(.init(modifiers: 1, keys: [4]))])
        _ = router.process(route: .keyboard, device: 1, usage: 4, value: 0, context: app)
        _ = router.process(route: .keyboard, device: 1, usage: 224, value: 0, context: app)
        XCTAssertEqual(router.process(route: .button, device: 2, usage: 1, value: 0, context: app),
                       [.auxiliary(.pointer(.init()))])
        XCTAssertFalse(router.failed)
    }

    func testButtonOnlyMappingCoexistsWithSameFlagsKeyboardMapping() {
        let button = RemapRule(title: "Left to right", input: Stroke(kind: "mouse", code: 0),
                               actions: [Action(stroke: Stroke(kind: "mouse", code: 1))])
        let key = RemapRule(title: "A to B", input: Stroke(code: 0), actions: [Action(stroke: Stroke(code: 11))])
        var router = HIDInputRouter(rules: [button, key])
        XCTAssertEqual(router.process(route: .keyboard, device: 1, usage: 4, value: 1, context: app),
                       [.keyboard(.init(keys: [5]))])
        XCTAssertEqual(router.process(route: .button, device: 2, usage: 1, value: 1, context: app),
                       [.auxiliary(.pointer(.init(buttons: 2)))])
        XCTAssertEqual(router.process(route: .keyboard, device: 1, usage: 4, value: 0, context: app),
                       [.keyboard(.init())])
        XCTAssertEqual(router.process(route: .keyboard, device: 1, usage: 4, value: 1, context: app),
                       [.keyboard(.init(keys: [5]))])
        XCTAssertEqual(router.process(route: .button, device: 2, usage: 1, value: 0, context: app),
                       [.auxiliary(.pointer(.init()))])
        XCTAssertEqual(router.process(route: .keyboard, device: 1, usage: 4, value: 0, context: app),
                       [.keyboard(.init())])
    }

    func testPhysicalButtonCollidingWithMappedOutputHasSeparateOwnership() {
        let button = RemapRule(title: "Left to right", input: Stroke(kind: "mouse", code: 0),
                               actions: [Action(stroke: Stroke(kind: "mouse", code: 1))])
        var router = HIDInputRouter(rules: [button])
        XCTAssertEqual(router.process(route: .button, device: 2, usage: 1, value: 1, context: app),
                       [.auxiliary(.pointer(.init(buttons: 2)))])
        XCTAssertEqual(router.process(route: .button, device: 2, usage: 2, value: 1, context: app),
                       [.auxiliary(.pointer(.init())), .auxiliary(.pointer(.init(buttons: 2)))])
        XCTAssertTrue(router.process(route: .button, device: 2, usage: 1, value: 0, context: app).isEmpty)
        XCTAssertEqual(router.process(route: .button, device: 2, usage: 2, value: 0, context: app),
                       [.auxiliary(.pointer(.init()))])
    }

    func testScrollReleasesTranslatedGestureBeforeForwardingPhysicalWheel() {
        var router = HIDInputRouter(rules: [rule])
        _ = router.process(route: .keyboard, device: 1, usage: 224, value: 1, context: app)
        _ = router.process(route: .button, device: 2, usage: 1, value: 1, context: app)
        XCTAssertEqual(router.process(route: .wheel, device: 2, usage: 0x38, value: 1, context: app),
                       [.auxiliary(.pointer(.init())), .keyboard(.init(modifiers: 1)),
                        .auxiliary(.pointer(.init(wheel: 1)))])
        XCTAssertTrue(router.process(route: .button, device: 2, usage: 1, value: 0, context: app).isEmpty)
        XCTAssertEqual(router.removeDevice(1), [.keyboard(.init())])
    }

    func testAuxiliaryDuplicateAndReleaseDoNotInterruptTranslatedPointer() {
        var router = HIDInputRouter(rules: [rule])
        _ = router.process(route: .consumer, device: 3, usage: 0xe9, value: 1, context: app)
        _ = router.process(route: .keyboard, device: 1, usage: 224, value: 1, context: app)
        _ = router.process(route: .button, device: 2, usage: 1, value: 1, context: app)
        XCTAssertTrue(router.process(route: .consumer, device: 3, usage: 0xe9, value: 1, context: app).isEmpty)
        XCTAssertTrue(router.process(route: .system, device: 4, usage: 0x81, value: 0, context: app).isEmpty)
        XCTAssertEqual(router.process(route: .consumer, device: 3, usage: 0xe9, value: 0, context: app),
                       [.auxiliary(.consumer([]))])
        XCTAssertEqual(router.process(route: .x, device: 2, usage: 0x30, value: 3, context: app),
                       [.auxiliary(.pointer(.init(buttons: 1, x: 3)))])
        XCTAssertEqual(router.process(route: .button, device: 2, usage: 1, value: 0, context: app),
                       [.auxiliary(.pointer(.init())), .keyboard(.init(modifiers: 1))])
    }

    func testTerminalNeutralizationAfterFailureClearsAllOwnership() {
        var router = HIDInputRouter(rules: [rule])
        _ = router.process(route: .keyboard, device: 1, usage: 224, value: 1, context: app)
        _ = router.process(route: .keyboard, device: 2, usage: 4, value: 1, context: app)
        _ = router.process(route: .button, device: 3, usage: 1, value: 1, context: app)
        _ = router.process(route: .consumer, device: 4, usage: 0xe9, value: 1, context: app)
        _ = router.process(route: .system, device: 4, usage: 0x81, value: 1, context: app)
        XCTAssertTrue(router.process(route: .button, device: 3, usage: 33, value: 1, context: app).isEmpty)
        XCTAssertTrue(router.failed)
        XCTAssertEqual(router.terminate(), [.auxiliary(.pointer(.init())), .keyboard(.init()),
                                            .auxiliary(.consumer([])), .auxiliary(.system([]))])
        XCTAssertTrue(router.terminated)
        XCTAssertFalse(router.requiresFreshMotionContext)
        XCTAssertTrue(router.terminate().isEmpty)
        XCTAssertTrue(router.process(route: .keyboard, device: 1, usage: 4, value: 1, context: app).isEmpty)
        XCTAssertTrue(router.removeDevice(4).isEmpty)
        XCTAssertTrue(router.advance(context: terminal).isEmpty)
    }

    func testMixedDeviceTerminalRecoveryStress() {
        // Fixed seed, no device IO, 100000 deterministic mixed input
        // transitions including duplicate values, focus change and removal.
        var seed: UInt64 = 0x123456789abcdef0
        func next() -> UInt64 {
            seed = seed &* 6364136223846793005 &+ 1
            return seed >> 32
        }
        let neutral: [HIDOutputReport] = [.auxiliary(.pointer(.init())), .keyboard(.init()),
                                          .auxiliary(.consumer([])), .auxiliary(.system([]))]
        let mapping = RemapRule(title: "Fn output", input: Stroke(code: 0, modifiers: Modifiers.control),
                                actions: [Action(stroke: Stroke(code: 123, modifiers: Modifiers.fn | Modifiers.control))])
        for session in 0..<1000 {
            var router = HIDInputRouter(rules: [rule, mapping])
            for step in 0..<100 {
                let device = next() % 4 + 1
                let context = next() % 4 == 0 ? terminal : app
                let down = Int64(next() % 2)
                let result: [HIDOutputReport]
                switch next() % 7 {
                case 0: result = router.process(route: .keyboard, device: device, usage: 224, value: down, context: context, now: Double(session * 100 + step))
                case 1: result = router.process(route: .keyboard, device: device, usage: 4, value: down, context: context, now: Double(session * 100 + step))
                case 2: result = router.process(route: .button, device: device, usage: UInt16(next() % 3 + 1), value: down, context: context)
                case 3: result = router.process(route: .consumer, device: device, usage: 0xe9, value: down, context: context)
                case 4: result = router.process(route: .system, device: device, usage: 0x81, value: down, context: context)
                case 5: result = router.process(route: .wheel, device: device, usage: 0x38, value: Int64(next() % 3) - 1, context: context)
                default: result = router.removeDevice(device)
                }
                XCTAssertFalse(router.failed)
                for report in result {
                    if case .keyboard(let keyboard) = report {
                        XCTAssertLessThanOrEqual(keyboard.keys.count, 32)
                        XCTAssertEqual(keyboard.keys, Array(Set(keyboard.keys)).sorted())
                    }
                }
            }
            XCTAssertEqual(router.terminate(), neutral)
            XCTAssertTrue(router.terminated)
            XCTAssertFalse(router.requiresFreshMotionContext)
            XCTAssertTrue(router.advance(context: app).isEmpty)
        }
    }
}
