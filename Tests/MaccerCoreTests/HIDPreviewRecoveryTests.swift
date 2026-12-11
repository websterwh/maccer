import XCTest
@testable import MaccerCore

final class HIDPreviewRecoveryTests: XCTestCase {
    func testUnusedAuthorizationExpires() {
        var state = HIDPreviewRecovery(now: 10)
        XCTAssertFalse(state.shouldRestoreNative(leaseAvailable: true, now: 129))
        XCTAssertTrue(state.shouldRestoreNative(leaseAvailable: true, now: 130))
    }

    func testHelperMustReleaseLeaseBeforeRestoring() {
        var state = HIDPreviewRecovery(now: 10)
        XCTAssertFalse(state.shouldRestoreNative(leaseAvailable: false, now: 20))
        XCTAssertFalse(state.shouldRestoreNative(leaseAvailable: false, now: 1000))
        XCTAssertTrue(state.observedHelper)
        XCTAssertTrue(state.shouldRestoreNative(leaseAvailable: true, now: 1001))
    }

    func testStartupRecoveryDoesNotWaitForUnusedWindow() {
        var state = HIDPreviewRecovery(now: 10, authorizationWindow: 0)
        XCTAssertFalse(state.shouldRestoreNative(leaseAvailable: false, now: 10))
        XCTAssertTrue(state.shouldRestoreNative(leaseAvailable: true, now: 11))
    }
}
