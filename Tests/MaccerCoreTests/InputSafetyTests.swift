import XCTest
@testable import MaccerCore

final class InputSafetyTests: XCTestCase {
    func testSlowOrInvalidCallbackCannotBeginSyntheticAction() {
        XCTAssertTrue(InputSafety.withinCallbackBudget(elapsed: 0.001))
        XCTAssertTrue(InputSafety.withinCallbackBudget(elapsed: 0.080))
        XCTAssertFalse(InputSafety.withinCallbackBudget(elapsed: 0.335))
        XCTAssertFalse(InputSafety.withinCallbackBudget(elapsed: -.infinity))
        XCTAssertFalse(InputSafety.withinCallbackBudget(elapsed: .nan))
    }

    func testActivationRequiresNeutralInputAndNormalApplication() {
        func allowed(_ bundle: String? = "org.mozilla.firefox", _ mods: UInt64 = 0,
                     button: Bool = false, key: Bool = false, secure: Bool = false, menu: Bool = false) -> Bool {
            InputSafety.mayActivate(bundle: bundle, modifiers: mods, buttonDown: button,
                                    keyDown: key, secureInput: secure, menuTracking: menu)
        }
        XCTAssertTrue(allowed())
        XCTAssertTrue(allowed("org.mozilla.firefox", Modifiers.caps))
        XCTAssertFalse(allowed("com.apple.systempreferences"))
        XCTAssertFalse(allowed("com.apple.SecurityAgent"))
        XCTAssertFalse(allowed(nil))
        XCTAssertFalse(allowed("org.mozilla.firefox", Modifiers.control))
        XCTAssertFalse(allowed(button: true))
        XCTAssertFalse(allowed(key: true))
        XCTAssertFalse(allowed(secure: true))
        XCTAssertFalse(allowed(menu: true))
    }

    func testOnlyChangedOutputsRequireSyntheticRelease() {
        XCTAssertFalse(InputSafety.needsSyntheticRelease(input: Stroke(code: 0, modifiers: Modifiers.control),
                                                        output: Stroke(code: 0, modifiers: Modifiers.command)))
        XCTAssertFalse(InputSafety.needsSyntheticRelease(input: Stroke(kind: "mouse", code: 0),
                                                        output: Stroke(kind: "mouse", code: 0, modifiers: Modifiers.command)))
        XCTAssertTrue(InputSafety.needsSyntheticRelease(input: Stroke(code: 0), output: Stroke(code: 1)))
        XCTAssertTrue(InputSafety.needsSyntheticRelease(input: Stroke(kind: "mouse", code: 0),
                                                       output: Stroke(kind: "mouse", code: 1)))
    }
}
