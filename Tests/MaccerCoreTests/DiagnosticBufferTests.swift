import XCTest
@testable import MaccerCore

final class DiagnosticBufferTests: XCTestCase {
    func testOptInAndExpiry() {
        var buffer = DiagnosticBuffer(duration: 2)
        buffer.append("before", at: 1)
        XCTAssertTrue(buffer.lines.isEmpty)
        buffer.start(at: 10)
        buffer.append("inside", at: 11)
        buffer.append("expired", at: 12)
        XCTAssertFalse(buffer.isActive(at: 12))
        XCTAssertEqual(buffer.lines.count, 1)
        buffer.stop(at: 13)
        XCTAssertEqual(buffer.stoppedAt, 12)
    }
    func testCapacityAndDiscard() {
        var buffer = DiagnosticBuffer(capacity: 2)
        buffer.start(at: 1)
        for i in 1...4 { buffer.append("entry \(i)", at: Double(i)) }
        XCTAssertEqual(buffer.lines.count, 2)
        XCTAssertEqual(buffer.omitted, 2)
        buffer.clear()
        XCTAssertFalse(buffer.hasSession)
        XCTAssertTrue(buffer.lines.isEmpty)
        XCTAssertEqual(buffer.omitted, 0)
    }
    func testLineLimitAndSanitization() {
        var buffer = DiagnosticBuffer()
        buffer.start(at: 0)
        buffer.append("first\nsecond", at: 1)
        buffer.append(String(repeating: "x", count: 1000), at: 2)
        XCTAssertFalse(buffer.lines[0].contains("\n"))
        XCTAssertLessThan(buffer.lines[1].count, 620)
    }
    func testStopAndRestart() {
        var buffer = DiagnosticBuffer()
        buffer.start(at: 1)
        buffer.append("first", at: 2)
        buffer.stop(at: 3)
        buffer.append("after", at: 4)
        XCTAssertEqual(buffer.lines.count, 1)
        buffer.start(at: 5)
        XCTAssertTrue(buffer.lines.isEmpty)
        XCTAssertTrue(buffer.isActive(at: 6))
    }
}
