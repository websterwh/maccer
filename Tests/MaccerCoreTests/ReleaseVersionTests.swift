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


extension ReleaseVersionTests {
    func testLatestLookupCacheBuster() {
        let repo = "websterwh/maccer"
        let first = ReleaseVersion.githubLatestURL(repository: repo)
        let second = ReleaseVersion.githubLatestURL(repository: repo)
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(first.scheme, "https")
        XCTAssertEqual(first.host, "github.com")
        XCTAssertEqual(first.path, "/websterwh/maccer/releases/latest")
        XCTAssertEqual(URLComponents(url: first, resolvingAgainstBaseURL: false)?.queryItems?.first?.name, "maccer_check")
        XCTAssertNil(ReleaseVersion.githubReleaseTag(first, repository: repo))
    }

    func testPublicReleaseRedirectValidation() {
        let repository = "websterwh/maccer"
        let base = "https://github.com/\(repository)/releases/tag/"
        XCTAssertEqual(ReleaseVersion.githubReleaseTag(URL(string: base + "v0.4.5")!, repository: repository), "v0.4.5")
        for url in [
            base + "v0.4.5-beta",
            base + "v0.4.5/extra",
            base + "v0.4.5?unexpected=1",
            "https://example.com/\(repository)/releases/tag/v0.4.5",
            "https://github.com/other/maccer/releases/tag/v0.4.5",
            "http://github.com/\(repository)/releases/tag/v0.4.5",
            "https://github.com/\(repository)/releases/latest"
        ] {
            XCTAssertNil(ReleaseVersion.githubReleaseTag(URL(string: url)!, repository: repository), url)
        }
    }
}
