import XCTest
@testable import MaccerCore

final class ReleaseVersionTests: XCTestCase {
    func testNumericOrdering() {
        XCTAssertLessThan(ReleaseVersion("v0.3.9")!, ReleaseVersion("0.3.10")!)
        XCTAssertLessThan(ReleaseVersion("0.3.10")!, ReleaseVersion("v0.4.0")!)
        XCTAssertEqual(ReleaseVersion("v0.4.0"), ReleaseVersion("0.4.0"))
    }
    func testRejectsUnstableOrMalformedTags() {
        for tag in ["v0.4.0-beta", "main", "v0.4", "v0..4", "v0.4.-1", "v0.4.0/other"] {
            XCTAssertNil(ReleaseVersion(tag))
        }
    }
}
