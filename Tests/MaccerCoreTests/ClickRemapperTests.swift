import XCTest
@testable import MaccerCore

final class ClickRemapperTests: XCTestCase {
    private var engine = ClickRemapper()

    func testControlFromEitherKeyboardOnPrimaryPointer() {
        for side: UInt64 in [0, 1, 0x2000, 0x2001] {
            let raw = Modifiers.control | Modifiers.shift | 2 | side
            let input = Stroke(kind: "mouse", code: 0, modifiers: ClickRemapper.pointerModifiers(raw), sides: raw & Modifiers.sideMask)
            let output = ClickRemapper.commandClick(input)
            XCTAssertEqual(output.modifiers, Modifiers.command | Modifiers.shift)
            XCTAssertEqual(output.sides, 2 | (side & 0x2000 == 0 ? 8 : 16))
        }
        XCTAssertEqual(ClickRemapper.pointerModifiers(0x2000), Modifiers.control)
        XCTAssertEqual(ClickRemapper.pointerModifiers(1 | 32), Modifiers.control | Modifiers.option)
    }

    func testNewTapAfterLostReleaseStartsAnotherGesture() {
        var state = NativePhysicalOwnership()
        let primary = Stroke(kind: "mouse", code: 0)
        XCTAssertTrue(state.down(primary))
        XCTAssertTrue(state.down(primary))
        XCTAssertTrue(state.up(primary))
        XCTAssertTrue(state.isNeutral)
    }

    private func event(_ phase: ClickRemapper.Phase, control: Bool = true,
                       command: Bool = false, option: Bool = false,
                       enabled: Bool = true, inScope: Bool = true) -> Bool {
        engine.shouldRemap(phase, control: control, command: command, option: option,
                           enabled: enabled, inScope: inScope)
    }

    func testControlClick() {
        XCTAssertTrue(event(.down))
        XCTAssertTrue(event(.up))
        XCTAssertFalse(event(.up))
    }

    func testReleaseControlBeforeMouseUp() {
        XCTAssertTrue(event(.down))
        XCTAssertTrue(event(.drag, control: false))
        XCTAssertTrue(event(.up, control: false))
    }

    func testNormalClickDoesNotChangeMidGesture() {
        XCTAssertFalse(event(.down, control: false))
        XCTAssertFalse(event(.drag))
        XCTAssertFalse(event(.up))
    }

    func testDisabledOrOutOfScope() {
        XCTAssertFalse(event(.down, enabled: false))
        XCTAssertFalse(event(.up))
        XCTAssertFalse(event(.down, inScope: false))
        XCTAssertFalse(event(.up))
    }

    func testExistingCommandAndOptionShortcutsRemainUnchanged() {
        XCTAssertFalse(event(.down, command: true))
        XCTAssertFalse(event(.up))
        XCTAssertFalse(event(.down, option: true))
        XCTAssertFalse(event(.up))
    }

    func testScopeChangeDoesNotSplitGesture() {
        XCTAssertTrue(event(.down))
        XCTAssertTrue(event(.up, enabled: false, inScope: false))
    }

    func testReset() {
        XCTAssertTrue(event(.down))
        engine.reset()
        XCTAssertFalse(event(.up))
    }

    func testSelectedApplicationScope() {
        let scope = ApplicationScope(systemWide: false, identifiers: ["org.mozilla.firefox", "com.example.custom"])
        XCTAssertTrue(scope.contains("org.mozilla.firefox"))
        XCTAssertTrue(scope.contains("com.example.custom"))
        XCTAssertFalse(scope.contains("com.apple.Safari"))
        XCTAssertFalse(scope.contains("com.apple.finder"))
        XCTAssertFalse(scope.contains(nil))
    }

    func testEmptySelectionDoesNotRemap() {
        let scope = ApplicationScope(systemWide: false, identifiers: [])
        XCTAssertFalse(scope.contains("org.mozilla.firefox"))
        XCTAssertFalse(scope.contains(nil))
    }

    func testSystemWideIgnoresSelection() {
        let scope = ApplicationScope(systemWide: true, identifiers: ["org.mozilla.firefox"])
        XCTAssertTrue(scope.contains("com.apple.finder"))
        XCTAssertTrue(scope.contains(nil))
    }
}
