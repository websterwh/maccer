import XCTest
@testable import MaccerCore

final class SelfTestContextTests: XCTestCase {
    func testAppAndVariableConditions() {
        var rule = RemapRule(title: "Finder", input: Stroke(code: 51), actions: [Action(stroke: Stroke(code: 33))])
        rule.conditions = [
            Condition(type: "frontmost_application_if", bundles: ["^com\\.apple\\.finder$"]),
            Condition(type: "focused_nontext"),
            Condition(type: "variable_unless", name: "accessibility.focused_ui_element.role_string", value: "0")
        ]
        let context = SelfTestContext.find(for: rule)
        XCTAssertEqual(context?.bundle, "com.apple.finder")
        XCTAssertEqual(context?.values["accessibility.focused_ui_element.role_string"], "AXOutline")
    }
    func testImpossibleContextSkipped() {
        var rule = RemapRule(title: "Conflict", input: Stroke(code: 1), actions: [Action(stroke: Stroke(code: 2))])
        rule.conditions = [
            Condition(type: "frontmost_application_if", bundles: ["^com\\.example\\.Only$"]),
            Condition(type: "frontmost_application_unless", bundles: ["^com\\.example\\.Only$"])
        ]
        XCTAssertNil(SelfTestContext.find(for: rule))
    }
}
