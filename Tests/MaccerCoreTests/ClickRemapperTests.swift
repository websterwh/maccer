import XCTest
@testable import MaccerCore

final class ClickRemapperTests: XCTestCase {
    private var engine = ClickRemapper()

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

    func testBrowserScope() {
        XCTAssertTrue(BrowserScope.contains("org.mozilla.firefox"))
        XCTAssertTrue(BrowserScope.contains("com.apple.Safari"))
        XCTAssertTrue(BrowserScope.contains("com.google.Chrome"))
        XCTAssertFalse(BrowserScope.contains("com.apple.finder"))
        XCTAssertFalse(BrowserScope.contains(nil))
    }
}
