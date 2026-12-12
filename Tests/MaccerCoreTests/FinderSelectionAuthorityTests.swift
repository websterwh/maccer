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

    func testBoundedAXArrayRequestCountsRejectOversizedResponses() {
        for count in [-1, 25, 64, 65, Int.max] {
            XCTAssertEqual(FinderSelectionAuthority.boundedAttributeCount(count, children: true),
                           count >= 0 && count <= 24, "AXChildren count \(count)")
            XCTAssertEqual(FinderSelectionAuthority.boundedAttributeCount(count, children: false),
                           count >= 0 && count <= 64, "AXSelectedRows/Children count \(count)")
        }
        XCTAssertTrue(FinderSelectionAuthority.boundedAttributeCount(0, children: true))
        XCTAssertTrue(FinderSelectionAuthority.boundedAttributeCount(24, children: true))
        XCTAssertTrue(FinderSelectionAuthority.boundedAttributeCount(64, children: false))
    }

    func testOversizedOrNonCanonicalURLCannotAuthenticateFinderSelection() throws {
        try fixture { directory in
            let path = String(repeating: "a", count: Int(MAXPATHLEN) + 8)
            XCTAssertNil(FinderSelectionAuthority.localPathBytes(
                URL(fileURLWithPath: directory.appendingPathComponent(path).path)))
            for raw in ["file:///tmp/a//b", "file:///tmp/a/%2F", "file:///tmp/%2E%2E/b",
                        "file:///tmp/a%2fb", "file:///tmp/a%00b"] {
                guard let url = URL(string: raw) else { continue }
                XCTAssertNil(FinderSelectionAuthority.localPathBytes(url), raw)
                XCTAssertFalse(FinderSelectionAuthority.sameFileURLs([url], [url]), raw)
            }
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

    // MARK: - Synthetic AX hierarchy fixtures

    private final class AXFixture: FinderSelectionAuthority.Reader {
        struct Node: Hashable { let id: String }

        struct Item {
            var role: String
            var pid: pid_t = 4242
            var parent: Node?
            var subrole: FinderSelectionAuthority.Field<String> = .unavailable
            var identifier: FinderSelectionAuthority.Field<String> = .unavailable
            var children: FinderSelectionAuthority.Field<[Node]> = .unavailable
            var rows: FinderSelectionAuthority.Field<[Node]> = .unavailable
            var selectedChildren: FinderSelectionAuthority.Field<[Node]> = .unavailable
            var fileURL: FinderSelectionAuthority.Field<URL> = .unavailable
            var writable: Bool? = false
        }

        let processID: pid_t = 4242
        var items: [Node: Item] = [:]
        var focus = Node(id: "outline")
        var window = Node(id: "window")
        var permitted = true
        var remainingReads = Int.max
        var readCounts: [String: Int] = [:]

        func key(_ id: String) -> Node { Node(id: id) }
        func put(_ id: String, role: String, parent: String? = nil, file: URL? = nil) {
            let node = key(id)
            var item = Item(role: role, parent: parent.map(key))
            if let file { item.fileURL = .value(file) }
            items[node] = item
            if let parent {
                mutate(parent) {
                    let existing: [Node]
                    if case .value(let children) = $0.children { existing = children }
                    else { existing = [] }
                    $0.children = .value(existing + [node])
                }
            }
        }

        func mutate(_ id: String, _ change: (inout Item) -> Void) {
            let node = key(id)
            guard var item = items[node] else { preconditionFailure("Unknown fixture node \(id)") }
            change(&item)
            items[node] = item
        }

        private func read(_ item: Node, _ field: String) -> Item? {
            guard permitted, remainingReads > 0 else { return nil }
            remainingReads -= 1
            readCounts["\(item.id):\(field)", default: 0] += 1
            return items[item]
        }

        func valid() -> Bool { permitted && remainingReads > 0 }
        func belongsToFinder(_ item: Node) -> Bool {
            read(item, "pid")?.pid == processID
        }
        func focused() -> Node? {
            read(focus, "focus") == nil ? nil : focus
        }
        func focusedWindow() -> Node? {
            read(window, "window") == nil ? nil : window
        }
        func role(_ item: Node) -> String? { read(item, "role")?.role }
        func subrole(_ item: Node) -> FinderSelectionAuthority.Field<String> {
            read(item, "subrole")?.subrole ?? .failure
        }
        func identifier(_ item: Node) -> FinderSelectionAuthority.Field<String> {
            read(item, "identifier")?.identifier ?? .failure
        }
        func selectedTextWritable(_ item: Node) -> Bool? {
            read(item, "selectedTextWritable")?.writable
        }
        func parent(_ item: Node) -> Node? { read(item, "parent")?.parent }
        func children(_ item: Node) -> FinderSelectionAuthority.Field<[Node]> {
            read(item, "children")?.children ?? .failure
        }
        func selectedRows(_ item: Node) -> FinderSelectionAuthority.Field<[Node]> {
            read(item, "rows")?.rows ?? .failure
        }
        func selectedChildren(_ item: Node) -> FinderSelectionAuthority.Field<[Node]> {
            read(item, "selectedChildren")?.selectedChildren ?? .failure
        }
        func url(_ item: Node) -> FinderSelectionAuthority.Field<URL> {
            read(item, "url")?.fileURL ?? .failure
        }
    }

    private func listFixture(_ directory: URL) -> (AXFixture, [URL]) {
        let r = AXFixture()
        let files = [directory.appendingPathComponent("quarterly-report.txt"),
                     directory.appendingPathComponent("photo 100%.heic")]
        r.put("window", role: "AXWindow")
        r.put("split", role: "AXSplitGroup", parent: "window")
        r.put("outline", role: "AXOutline", parent: "split")
        r.put("rowA", role: "AXRow", parent: "outline")
        r.put("iconA", role: "AXImage", parent: "rowA", file: files[0])
        r.put("labelA", role: "AXStaticText", parent: "rowA")
        r.put("rowB", role: "AXRow", parent: "outline")
        r.put("iconB", role: "AXImage", parent: "rowB", file: files[1])
        r.put("labelB", role: "AXStaticText", parent: "rowB")
        r.mutate("outline") {
            $0.rows = .value([r.key("rowA"), r.key("rowB")])
            $0.selectedChildren = .value([r.key("iconB"), r.key("iconA")])
        }
        return (r, files)
    }

    func testListViewRowsAndChildrenWithNestedAXURLsAgree() throws {
        try fixture { directory in
            let (reader, files) = listFixture(directory)
            let evidence = try XCTUnwrap(FinderSelectionAuthority.validatedEvidence(
                using: reader, finderURLs: { [files[1], files[0]] }
            ))
            XCTAssertEqual(evidence.focus.id, "outline")
            XCTAssertEqual(evidence.window.id, "window")
            XCTAssertEqual(evidence.container.id, "outline")
            XCTAssertEqual(evidence.rows?.count, 2)
            XCTAssertEqual(evidence.children?.count, 2)
            XCTAssertEqual(evidence.rows?.first?.owners, [reader.key("iconA")])
            // Each AX attribute is read only once per snapshot, even though
            // rows/children share descendants and ancestry.
            XCTAssertLessThanOrEqual(reader.readCounts["iconA:role", default: 0], 2)
            XCTAssertLessThanOrEqual(reader.readCounts["rowA:parent", default: 0], 2)
        }
    }

    func testIconViewAndColumnBrowserSelectedChildren() throws {
        try fixture { directory in
            let file = directory.appendingPathComponent("folder", isDirectory: true)
            for containerRole in ["AXGroup", "AXBrowser", "AXGrid"] {
                let reader = AXFixture()
                reader.put("window", role: "AXWindow")
                reader.put("split", role: "AXSplitGroup", parent: "window")
                reader.put("outline", role: containerRole, parent: "split")
                reader.put("item", role: "AXLayoutItem", parent: "outline")
                reader.put("image", role: "AXImage", parent: "item", file: file)
                reader.mutate("outline") { $0.selectedChildren = .value([reader.key("item")]) }
                XCTAssertNotNil(FinderSelectionAuthority.validatedEvidence(
                    using: reader, finderURLs: { [file] }), "Rejected \(containerRole)")
            }
        }
    }

    func testChangedFocusedRowWithSameFilenameIsRejected() throws {
        try fixture { directory in
            let (reader, files) = listFixture(directory)
            reader.put("otherFocus", role: "AXRow", parent: "outline")
            XCTAssertNil(FinderSelectionAuthority.validatedEvidence(using: reader, finderURLs: {
                reader.focus = reader.key("otherFocus")
                return files
            }))
        }
    }

    func testChangedWindowAndParentAncestryIsRejected() throws {
        try fixture { directory in
            let (reader, files) = listFixture(directory)
            reader.put("anotherWindow", role: "AXWindow")
            XCTAssertNil(FinderSelectionAuthority.validatedEvidence(using: reader, finderURLs: {
                reader.mutate("split") { $0.parent = reader.key("anotherWindow") }
                reader.window = reader.key("anotherWindow")
                return files
            }))
        }
    }

    func testChangedFocusPathUnderSameWindowIsRejected() throws {
        try fixture { directory in
            let (reader, files) = listFixture(directory)
            reader.put("otherSplit", role: "AXSplitGroup", parent: "window")
            XCTAssertNil(FinderSelectionAuthority.validatedEvidence(using: reader, finderURLs: {
                reader.mutate("outline") { $0.parent = reader.key("otherSplit") }
                reader.mutate("otherSplit") { $0.children = .value([reader.key("outline")]) }
                return files
            }))
        }
    }

    func testSelectedRowMovedToDifferentBranchUnderSameContainerIsRejected() throws {
        try fixture { directory in
            let (reader, files) = listFixture(directory)
            reader.put("intermediateGroup", role: "AXGroup", parent: "outline")
            XCTAssertNil(FinderSelectionAuthority.validatedEvidence(using: reader, finderURLs: {
                reader.mutate("rowA") { $0.parent = reader.key("intermediateGroup") }
                reader.mutate("intermediateGroup") { $0.children = .value([reader.key("rowA")]) }
                reader.mutate("outline") {
                    $0.children = .value([reader.key("intermediateGroup"), reader.key("rowB")])
                }
                return files
            }))
        }
    }

    func testSameURLWithReplacementAXOwnerIsRejected() throws {
        try fixture { directory in
            let (reader, files) = listFixture(directory)
            reader.mutate("outline") { $0.selectedChildren = .unavailable }
            reader.put("replacementIcon", role: "AXImage", parent: "rowA", file: files[0])
            // Restore the initial actual child tree so mutation occurs only
            // after the Finder reply.
            reader.mutate("rowA") { $0.children = .value([reader.key("iconA"), reader.key("labelA")]) }
            XCTAssertNil(FinderSelectionAuthority.validatedEvidence(using: reader, finderURLs: {
                reader.mutate("rowA") { $0.children = .value([reader.key("replacementIcon"), reader.key("labelA")]) }
                return files
            }))
        }
    }

    func testSameAXURLOwnerReparentedWithinSelectedRowIsRejected() throws {
        try fixture { directory in
            let (reader, files) = listFixture(directory)
            reader.mutate("outline") { $0.selectedChildren = .unavailable }
            reader.put("originalGroup", role: "AXGroup", parent: "rowA")
            reader.put("replacementGroup", role: "AXGroup", parent: "rowA")
            reader.mutate("iconA") { $0.parent = reader.key("originalGroup") }
            reader.mutate("originalGroup") { $0.children = .value([reader.key("iconA")]) }
            reader.mutate("rowA") {
                $0.children = .value([reader.key("originalGroup"), reader.key("labelA")])
            }
            XCTAssertNil(FinderSelectionAuthority.validatedEvidence(using: reader, finderURLs: {
                reader.mutate("iconA") { $0.parent = reader.key("replacementGroup") }
                reader.mutate("replacementGroup") { $0.children = .value([reader.key("iconA")]) }
                reader.mutate("rowA") {
                    $0.children = .value([reader.key("replacementGroup"), reader.key("labelA")])
                }
                return files
            }))
        }
    }

    func testStableSelectionReorderingKeepsExactElementURLAssignments() throws {
        try fixture { directory in
            let (reader, files) = listFixture(directory)
            let result = FinderSelectionAuthority.validatedEvidence(using: reader, finderURLs: {
                reader.mutate("outline") {
                    $0.rows = .value([reader.key("rowB"), reader.key("rowA")])
                    $0.selectedChildren = .value([reader.key("iconA"), reader.key("iconB")])
                }
                return files.reversed()
            })
            XCTAssertNotNil(result)
            XCTAssertEqual(result?.rows?.first?.element.id, "rowB")
        }
    }

    func testSelectedRowReplacedWithoutURLChangeIsRejected() throws {
        try fixture { directory in
            let (reader, files) = listFixture(directory)
            reader.mutate("outline") { $0.selectedChildren = .unavailable }
            reader.put("replacementRow", role: "AXRow", parent: "outline", file: files[0])
            XCTAssertNil(FinderSelectionAuthority.validatedEvidence(using: reader, finderURLs: {
                reader.mutate("outline") { $0.rows = .value([reader.key("replacementRow"), reader.key("rowB")]) }
                return files
            }))
        }
    }

    func testSidebarOrForeignPIDCannotJoinFocusedFileView() throws {
        try fixture { directory in
            let (sidebar, files) = listFixture(directory)
            sidebar.mutate("outline") { $0.subrole = .value("AXSourceList") }
            XCTAssertNil(FinderSelectionAuthority.validatedEvidence(using: sidebar, finderURLs: { files }))
            let (foreign, other) = listFixture(directory)
            foreign.mutate("iconA") { $0.pid = 9999 }
            XCTAssertNil(FinderSelectionAuthority.validatedEvidence(using: foreign, finderURLs: { other }))
            let (wrongParent, paths) = listFixture(directory)
            wrongParent.mutate("iconA") { $0.parent = wrongParent.key("window") }
            XCTAssertNil(FinderSelectionAuthority.validatedEvidence(using: wrongParent, finderURLs: { paths }))
        }
    }

    func testChangedSelectionOrConflictingAXURLsFail() throws {
        try fixture { directory in
            let (changed, files) = listFixture(directory)
            XCTAssertNil(FinderSelectionAuthority.validatedEvidence(using: changed, finderURLs: {
                changed.mutate("outline") { $0.rows = .value([changed.key("rowB")]) }
                return files
            }))
            let (conflict, urls) = listFixture(directory)
            conflict.mutate("iconA") { $0.fileURL = .value(urls[1]) }
            XCTAssertNil(FinderSelectionAuthority.validatedEvidence(using: conflict, finderURLs: { urls }))
        }
    }

    func testDeadlineExpiryDuringAXOrAfterFinderReadFails() throws {
        try fixture { directory in
            let (slow, files) = listFixture(directory)
            slow.remainingReads = 10
            XCTAssertNil(FinderSelectionAuthority.validatedEvidence(using: slow, finderURLs: { files }))
            let (expiresAfterFinder, urls) = listFixture(directory)
            XCTAssertNil(FinderSelectionAuthority.validatedEvidence(using: expiresAfterFinder, finderURLs: {
                expiresAfterFinder.permitted = false
                return urls
            }))
        }
    }

    func testProtectedTextFocusAndTransientAXFailuresDeny() throws {
        try fixture { directory in
            let (protected, files) = listFixture(directory)
            protected.mutate("outline") { $0.role = "AXTextField"; $0.writable = true }
            XCTAssertNil(FinderSelectionAuthority.validatedEvidence(using: protected, finderURLs: { files }))
            let (missingIdentifier, urls) = listFixture(directory)
            missingIdentifier.mutate("rowA") { $0.identifier = .failure }
            XCTAssertNil(FinderSelectionAuthority.validatedEvidence(using: missingIdentifier, finderURLs: { urls }))
            let (missingSelection, selection) = listFixture(directory)
            missingSelection.mutate("outline") { $0.selectedChildren = .failure }
            XCTAssertNil(FinderSelectionAuthority.validatedEvidence(using: missingSelection, finderURLs: { selection }))
        }
    }

    func testCyclicOrOverDeepSelectedHierarchyDeny() throws {
        try fixture { directory in
            let (cycle, files) = listFixture(directory)
            cycle.mutate("iconA") { $0.children = .value([cycle.key("rowA")]) }
            XCTAssertNil(FinderSelectionAuthority.validatedEvidence(using: cycle, finderURLs: { files }))
            let (deep, paths) = listFixture(directory)
            deep.mutate("rowA") { $0.children = .value([deep.key("x1")]) }
            var parent = "rowA"
            for level in 1...5 {
                let name = "x\(level)"
                deep.put(name, role: "AXGroup", parent: parent)
                parent = name
            }
            XCTAssertNil(FinderSelectionAuthority.validatedEvidence(using: deep, finderURLs: { paths }))
        }
    }

}
