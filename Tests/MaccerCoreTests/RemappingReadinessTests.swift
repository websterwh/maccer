import XCTest
@testable import MaccerCore

final class RemappingReadinessTests: XCTestCase {
    func testPartialPermissionNeverStartsTap() {
        for mask in 0..<8 {
            let state = RemappingReadiness(accessibility: mask & 1 != 0,
                                          listening: mask & 2 != 0,
                                          posting: mask & 4 != 0)
            XCTAssertEqual(state.mayRun(enabled: true, interrupted: false), mask == 7)
        }
    }

    func testPauseAndInterruptedCannotRunTap() {
        let state = RemappingReadiness(accessibility: true, listening: true, posting: true)
        XCTAssertFalse(state.mayRun(enabled: false, interrupted: false))
        XCTAssertFalse(state.mayRun(enabled: true, interrupted: true))
        XCTAssertTrue(state.mayRun(enabled: true, interrupted: false))
    }
}
