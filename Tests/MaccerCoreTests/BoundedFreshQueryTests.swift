import XCTest
@testable import MaccerCore

final class BoundedFreshQueryTests: XCTestCase {
    func testFreshResultsAreNeverCached() {
        let reader = BoundedFreshQuery<Int>(label: "test.fresh", maximumWait: 0.1)
        for value in 1...10 {
            XCTAssertEqual(reader.read(deadline: ProcessInfo.processInfo.systemUptime + 0.1) { _ in value }, value)
        }
    }

    func testExpiredDeadlineDoesNotSubmitWork() {
        let reader = BoundedFreshQuery<Int>(label: "test.expired", maximumWait: 0.1)
        XCTAssertNil(reader.read(deadline: ProcessInfo.processInfo.systemUptime - 1) { _ in
            XCTFail("expired operation was submitted")
            return 1
        })
    }

    func testStalledQueryDoesNotQueueMoreWorkOrReuseLateResult() {
        let reader = BoundedFreshQuery<Int>(label: "test.blocked", maximumWait: 0.03)
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let start = ProcessInfo.processInfo.systemUptime
        XCTAssertNil(reader.read(deadline: start + 1) { _ in
            entered.signal()
            _ = release.wait(timeout: .now() + 2)
            return 999
        })
        XCTAssertEqual(entered.wait(timeout: .now() + 1), .success)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 0.25)
        for _ in 0..<20 {
            XCTAssertNil(reader.read(deadline: ProcessInfo.processInfo.systemUptime + 0.1) { _ in
                XCTFail("work queued behind a stalled query")
                return 2
            })
        }
        release.signal()
        let recoveryDeadline = ProcessInfo.processInfo.systemUptime + 1
        var result: Int?
        while result == nil && ProcessInfo.processInfo.systemUptime < recoveryDeadline {
            result = reader.read(deadline: recoveryDeadline) { _ in 3 }
            if result == nil { Thread.sleep(forTimeInterval: 0.001) }
        }
        XCTAssertEqual(result, 3)
    }
}
