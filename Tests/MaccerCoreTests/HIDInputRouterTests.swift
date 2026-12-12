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
}
