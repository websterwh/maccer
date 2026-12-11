import XCTest
@testable import MaccerCore

final class UpdateScheduleTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1000)
    func testStartupHourlyRetryAndDisable() {
        var schedule = UpdateSchedule()
        XCTAssertFalse(schedule.isDue(at: now))
        schedule.configure(enabled: true, now: now)
        XCTAssertTrue(schedule.isDue(at: now.addingTimeInterval(5)))
        schedule.completed(success: true, now: now)
        XCTAssertEqual(schedule.nextCheck, now.addingTimeInterval(3600))
        schedule.completed(success: false, now: now)
        XCTAssertEqual(schedule.nextCheck, now.addingTimeInterval(900))
        schedule.retrySoon(now: now)
        XCTAssertEqual(schedule.nextCheck, now.addingTimeInterval(300))
        schedule.configure(enabled: false, now: now)
        schedule.completed(success: false, now: now)
        XCTAssertNil(schedule.nextCheck)
    }
    func testPostponedUpdateEventuallyReturns() {
        var schedule = UpdateSchedule()
        schedule.postpone(tag: "v0.4.11", now: now)
        XCTAssertFalse(schedule.canOffer(tag: "v0.4.11", now: now))
        XCTAssertTrue(schedule.canOffer(tag: "v0.4.12", now: now))
        XCTAssertTrue(schedule.canOffer(tag: "v0.4.11", now: now.addingTimeInterval(21600)))
    }
}
