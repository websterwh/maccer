import XCTest
@testable import MaccerCore

final class RemappingReadinessTests: XCTestCase {
    func testPartialPermissionNeverStartsTap() {
        for mask in 0..<8 {
            let state = RemappingReadiness(accessibility: mask & 1 != 0,
                                          listening: mask & 2 != 0,
                                          posting: mask & 4 != 0)
            XCTAssertEqual(state.mayRun(enabled: true, external: false, interrupted: false), mask == 7)
        }
    }

    func testPauseExternalAndInterruptedCannotRunTap() {
        let state = RemappingReadiness(accessibility: true, listening: true, posting: true)
        XCTAssertFalse(state.mayRun(enabled: false, external: false, interrupted: false))
        XCTAssertFalse(state.mayRun(enabled: true, external: true, interrupted: false))
        XCTAssertFalse(state.mayRun(enabled: true, external: false, interrupted: true))
        XCTAssertTrue(state.mayRun(enabled: true, external: false, interrupted: false))
    }
}
