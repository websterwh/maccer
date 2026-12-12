import Foundation
import XCTest
@testable import MaccerUserActions

/// Validation-only fixtures. These tests never query Finder, request
/// Automation permission, or send Apple events or filesystem mutations.
final class FinderSelectionAuthorityTests: XCTestCase {
    private func fixture(_ body: (URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("maccer-finder-authority-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try body(directory)
    }

    func testCanonicalLocalFileURLAndPathBytes() throws {
        try fixture { directory in
            let a = directory.appendingPathComponent(" 100% done #1!.txt")
            let b = directory.appendingPathComponent("cafe\u{301}.txt")
            XCTAssertNotNil(FinderSelectionAuthority.localPathBytes(a))
            XCTAssertNotNil(FinderSelectionAuthority.localPathBytes(b))
            let selectedFolder = URL(fileURLWithPath: directory.path, isDirectory: true)
            XCTAssertTrue(selectedFolder.absoluteString.hasSuffix("/"))
            XCTAssertEqual(FinderSelectionAuthority.localPathBytes(selectedFolder), Data(directory.path.utf8))
            XCTAssertNotEqual(FinderSelectionAuthority.localPathBytes(a),
                              FinderSelectionAuthority.localPathBytes(b))
            XCTAssertEqual(FinderSelectionAuthority.localPathBytes(a), Data(a.path.utf8))
        }
    }

    func testRejectsAmbiguousOrUnsafeFileURLSpelling() throws {
        try fixture { directory in
            let path = directory.path
            let strings = [
                "file:///tmp/a%2Fb", "file:///tmp/a%00b", "file:///tmp/%FF",
                "file:///tmp/../a", "file:///tmp/%2e%2e/a",
                "file:///tmp/a?query=1", "file:///tmp/a#fragment",
                "file://localhost/tmp/a", "https://example.com/file",
                "file:///"
            ]
            for string in strings {
                let result = URL(string: string).flatMap(FinderSelectionAuthority.localPathBytes)
                XCTAssertNil(result, "Unexpectedly accepted \(string)")
            }
            XCTAssertNil(FinderSelectionAuthority.localPathBytes(URL(fileURLWithPath: "/")))
            XCTAssertNil(FinderSelectionAuthority.localPathBytes(URL(string: "file://otherhost\(path)")!))
        }
    }

    func testExactAXAndAppleEventSelectionAgreement() throws {
        try fixture { directory in
            let a = directory.appendingPathComponent("a.txt")
            let b = directory.appendingPathComponent("b.txt")
            let c = directory.appendingPathComponent("c.txt")
            XCTAssertTrue(FinderSelectionAuthority.selectionsAgree(finder: [a, b], rows: [b, a], children: [a, b]))
            XCTAssertFalse(FinderSelectionAuthority.selectionsAgree(finder: [a, b], rows: [a, c], children: [a, b]))
            XCTAssertFalse(FinderSelectionAuthority.selectionsAgree(finder: [a, b], rows: [a, b], children: [b, c]))
            XCTAssertFalse(FinderSelectionAuthority.selectionsAgree(finder: [a, b], rows: [a, b], children: []))
            XCTAssertFalse(FinderSelectionAuthority.selectionsAgree(finder: [a, b], rows: nil, children: nil))
        }
    }

    func testSelectionsMustBeNonemptyUniqueAndByteIdentical() throws {
        try fixture { directory in
            let a = directory.appendingPathComponent("alpha")
            let b = directory.appendingPathComponent("beta")
            XCTAssertFalse(FinderSelectionAuthority.sameFileURLs([], []))
            XCTAssertFalse(FinderSelectionAuthority.sameFileURLs([a, a], [a, a]))
            XCTAssertFalse(FinderSelectionAuthority.selectionsAgree(finder: [a, b], rows: [a, a], children: nil))
            XCTAssertFalse(FinderSelectionAuthority.selectionsAgree(finder: [a], rows: [b], children: nil))
            XCTAssertTrue(FinderSelectionAuthority.selectionsAgree(finder: [a], rows: nil, children: [a]))
        }
    }

    func testUnicodeNormalizationCannotSubstituteAnotherFilename() throws {
        try fixture { directory in
            // URL(fileURLWithPath:) on macOS normalizes both spellings to
            // decomposed form. Exercise the original Apple-event URL bytes.
            let base = directory.absoluteString
            let composed = try XCTUnwrap(URL(string: base + "caf%C3%A9"))
            let decomposed = try XCTUnwrap(URL(string: base + "cafe%CC%81"))
            XCTAssertNil(FinderSelectionAuthority.localPathBytes(composed))
            XCTAssertNotNil(FinderSelectionAuthority.localPathBytes(decomposed))
            XCTAssertNotEqual(FinderSelectionAuthority.localPathBytes(composed),
                              FinderSelectionAuthority.localPathBytes(decomposed))
            XCTAssertFalse(FinderSelectionAuthority.sameFileURLs([composed], [decomposed]))
        }
    }

    func testSelectedSubtreeNeedsExactlyOneAuthoritativeURL() throws {
        try fixture { directory in
            let a = directory.appendingPathComponent("a")
            let b = directory.appendingPathComponent("b")
            XCTAssertNil(FinderSelectionAuthority.singleAuthoritativeURL([]))
            XCTAssertEqual(FinderSelectionAuthority.singleAuthoritativeURL([a, a, a]), a)
            XCTAssertNil(FinderSelectionAuthority.singleAuthoritativeURL([a, b]))
            XCTAssertNil(FinderSelectionAuthority.singleAuthoritativeURL(Array(repeating: a, count: 25)))
        }
    }

    func testSidebarUnknownAndTextRoleCannotAuthorizeSelection() {
        func safe(_ role: String, subrole: String? = nil, identifier: String? = nil) -> Bool {
            FinderSelectionAuthority.safeStructuralRole(role, subrole: subrole, identifier: identifier)
        }
        XCTAssertTrue(safe("AXOutline"))
        XCTAssertTrue(safe("AXRow"))
        XCTAssertFalse(safe("AXUnknown"))
        XCTAssertFalse(safe("AXUnrecognizedControl"))
        XCTAssertFalse(safe("AXSlider"))
        XCTAssertFalse(safe("AXSidebar"))
        XCTAssertFalse(safe("AXTextField"))
        XCTAssertFalse(safe("AXSecureTextField"))
        XCTAssertFalse(safe("AXSearchField"))
        XCTAssertFalse(safe("AXOutline", subrole: "AXSourceList"))
        XCTAssertFalse(safe("AXGroup", identifier: "com.apple.finder.sidebar"))
        XCTAssertFalse(safe("AXOutline", subrole: "AXUnknown"))
    }
}
