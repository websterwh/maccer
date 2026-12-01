import XCTest
@testable import MaccerCore

final class RuleDocumentTests: XCTestCase {
    func testRoundTripPreservesOrderAndEnabledState() throws {
        var a = RemapRule(title: "A", input: Stroke(code: 1), actions: [Action(stroke: Stroke(code: 2))])
        a.category = "Windows"
        var b = a
        b.id = UUID(); b.title = "B"; b.category = "Custom"; b.enabled = false
        var c = a
        c.id = UUID(); c.title = "C"
        let document = RuleDocument(rules: [a,b,c])
        XCTAssertEqual(document.categories.map(\.title), ["Windows", "Custom", "Windows"])
        let imported = try RuleImporter.decode(JSONEncoder().encode(document))
        XCTAssertEqual(imported.rules, [a,b,c])
    }
    func testGroupedKarabinerImport() throws {
        let json = #"{"categories":[{"title":"Windows","rules":[{"description":"Copy","manipulators":[{"type":"basic","from":{"key_code":"c"},"to":[{"key_code":"v"}]}]}]}]}"#
        let result = try RuleImporter.decode(Data(json.utf8))
        XCTAssertTrue(result.warnings.isEmpty)
        XCTAssertEqual(result.rules.first?.categoryName, "Windows")
    }
    func testLegacyFlatArray() throws {
        let a = RemapRule(title: "Old", input: Stroke(code: 1), actions: [Action(stroke: Stroke(code: 2))])
        let result = try RuleImporter.decode(JSONEncoder().encode([a]))
        XCTAssertEqual(result.rules, [a])
        XCTAssertEqual(result.rules.first?.categoryName, "Ungrouped")
    }
}
