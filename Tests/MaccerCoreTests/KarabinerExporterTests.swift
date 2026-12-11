import XCTest
@testable import MaccerCore

final class KarabinerExporterTests: XCTestCase {
    func testRoundTripAndOrder() throws {
        let json = #"{"title":"Keys","rules":[{"description":"A","manipulators":[{"type":"basic","from":{"key_code":"a","modifiers":{"mandatory":["left_control"],"optional":["caps_lock"]}},"to":[{"key_code":"a","modifiers":["left_command"]}],"conditions":[{"type":"frontmost_application_unless","bundle_identifiers":["^net[.]kovidgoyal[.]kitty$"]}]}]},{"description":"B","manipulators":[{"type":"basic","from":{"pointing_button":"button1"},"to":[{"pointing_button":"button2"}]}]}]}"#
        let input = try RuleImporter.decode(Data(json.utf8)).rules
        let out = try KarabinerExporter.encode(input)
        XCTAssertTrue(out.omitted.isEmpty)
        let decoded = try RuleImporter.decode(out.data)
        XCTAssertTrue(decoded.warnings.isEmpty)
        XCTAssertEqual(decoded.rules.count, input.count)
        for (a,b) in zip(input,decoded.rules) {
            XCTAssertEqual(a.input,b.input)
            XCTAssertEqual(a.optional,b.optional)
            XCTAssertEqual(a.actions,b.actions)
            XCTAssertEqual(a.conditions,b.conditions)
        }
    }
    func testDisabledAndFocusGuardOmitted() throws {
        var disabled = RemapRule(title: "Disabled", input: Stroke(code: 0), actions: [Action(stroke: Stroke(code: 1))])
        disabled.enabled = false
        var guarded = RemapRule(title: "Guarded", input: Stroke(code: 51), actions: [Action(stroke: Stroke(code: 51))])
        guarded.conditions = [Condition(type: "focused_nontext")]
        let safe = RemapRule(title: "Safe", input: Stroke(code: 0), actions: [Action(stroke: Stroke(code: 1))])
        let out = try KarabinerExporter.encode([disabled, guarded, safe])
        XCTAssertEqual(out.omitted.count,1)
        XCTAssertEqual(try RuleImporter.decode(out.data).rules.map(\.title),["Safe"])
        XCTAssertThrowsError(try KarabinerExporter.encode([guarded]))
    }
    func testLegacyScopeEscapesBundle() throws {
        let out = try KarabinerExporter.encode([], scope: ApplicationScope(systemWide: false, identifiers: ["org.example.app"]))
        let rule = try XCTUnwrap(try RuleImporter.decode(out.data).rules.first)
        XCTAssertEqual(rule.conditions.first?.bundles,["^org\\.example\\.app$"])
    }
}
