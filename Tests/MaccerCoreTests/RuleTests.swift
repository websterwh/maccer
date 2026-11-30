import XCTest
@testable import MaccerCore

final class RuleTests: XCTestCase {
    private func decode(_ json: String) throws -> ImportResult { try RuleImporter.decode(Data(json.utf8)) }

    func testClipboardHyperShortcut() throws {
        let result = try decode(#"{"description":"Clipboard","manipulators":[{"type":"basic","from":{"key_code":"v","modifiers":{"mandatory":["command"]}},"to":[{"key_code":"v","modifiers":["left_control","left_option","left_shift","left_command"]}]}]}"#)
        XCTAssertTrue(result.warnings.isEmpty)
        let rule = try XCTUnwrap(result.rules.first)
        XCTAssertTrue(rule.matches(Stroke(code: 9, modifiers: Modifiers.command)))
        XCTAssertFalse(rule.matches(Stroke(code: 9, modifiers: Modifiers.command | Modifiers.shift)))
        XCTAssertEqual(rule.actions.first?.stroke?.modifiers, Modifiers.control | Modifiers.option | Modifiers.shift | Modifiers.command)
    }
    func testAppScopeAndOptionalModifiers() throws {
        let result = try decode(#"{"rules":[{"description":"Navigation","manipulators":[{"type":"basic","from":{"key_code":"left_arrow","modifiers":{"mandatory":["control"],"optional":["any"]}},"to":[{"key_code":"left_arrow","modifiers":["option"]}],"conditions":[{"type":"frontmost_application_unless","bundle_identifiers":["^com[.]apple[.]Terminal$"],"file_paths":["Remote Desktop[.]app"]}]}]}]}"#)
        let rule = CompiledRule(try XCTUnwrap(result.rules.first))
        let input = Stroke(code: 123, modifiers: Modifiers.control | Modifiers.shift)
        XCTAssertTrue(rule.matches(input, bundle: "org.mozilla.firefox", path: "", variable: { _ in "0" }))
        XCTAssertFalse(rule.matches(input, bundle: "com.apple.Terminal", path: "", variable: { _ in "0" }))
        XCTAssertFalse(rule.matches(input, bundle: "", path: "/Applications/Remote Desktop.app", variable: { _ in "0" }))
    }
    func testFinderStateAndFocus() throws {
        let result = try decode(#"{"manipulators":[{"type":"basic","from":{"key_code":"v","modifiers":{"mandatory":["control"]}},"to":[{"key_code":"v","modifiers":["command","option"]},{"set_variable":{"name":"cut","value":0}}],"conditions":[{"type":"frontmost_application_if","bundle_identifiers":["^com[.]apple[.]finder$"]},{"type":"variable_if","name":"cut","value":1},{"type":"expression_unless","expression":"accessibility.focused_ui_element.role_string like 'AXText*'"}]}]}"#)
        let rule = CompiledRule(try XCTUnwrap(result.rules.first))
        let input = Stroke(code: 9, modifiers: Modifiers.control)
        XCTAssertTrue(rule.matches(input, bundle: "com.apple.finder", path: "", variable: { $0 == "cut" ? "1" : "AXOutline" }))
        XCTAssertFalse(rule.matches(input, bundle: "com.apple.finder", path: "", variable: { $0 == "cut" ? "1" : "AXTextField" }))
        XCTAssertFalse(rule.matches(input, bundle: "com.apple.finder", path: "", variable: { $0 == "cut" ? "0" : "AXOutline" }))
        XCTAssertEqual(rule.rule.actions.last?.kind, "variable")
    }
    func testSideSpecificAndDisplaySleep() throws {
        let result = try decode(#"{"manipulators":[{"type":"basic","from":{"key_code":"l","modifiers":{"mandatory":["left_command"]}},"to":[{"key_code":"power","modifiers":["control","shift"]}]}]}"#)
        XCTAssertTrue(result.warnings.isEmpty)
        let rule = try XCTUnwrap(result.rules.first)
        XCTAssertTrue(rule.matches(Stroke(code: 37, modifiers: Modifiers.command, sides: 8)))
        XCTAssertFalse(rule.matches(Stroke(code: 37, modifiers: Modifiers.command, sides: 16)))
        XCTAssertEqual(rule.actions.first?.kind, "displaySleep")
    }
    func testUnsupportedEntriesDoNotBecomeUnconditional() throws {
        let result = try decode(#"{"manipulators":[{"type":"basic","from":{"key_code":"v"},"to":[{"key_code":"c"}],"conditions":[{"type":"device_if"}]},{"type":"basic","from":{"key_code":"x"},"to":[{"key_code":"power"}]}]}"#)
        XCTAssertTrue(result.rules.isEmpty)
        XCTAssertEqual(result.warnings.count, 2)
    }
    func testNativeRoundTripAndMouseRule() throws {
        let rule = RemapRule(title: "Click", input: Stroke(kind: "mouse", code: 0, modifiers: Modifiers.control), actions: [Action(stroke: Stroke(kind: "mouse", code: 0, modifiers: Modifiers.command))])
        let imported = try RuleImporter.decode(JSONEncoder().encode([rule]))
        XCTAssertEqual(imported.rules, [rule])
        XCTAssertTrue(imported.warnings.isEmpty)
    }
    func testCommandTapAndShellAction() throws {
        let result = try decode(#"{"manipulators":[{"type":"basic","from":{"key_code":"left_command"},"to":[{"key_code":"left_command","lazy":true}],"to_if_alone":[{"apple_vendor_keyboard_key_code":"spotlight","repeat":false}],"parameters":{"basic.to_if_alone_timeout_milliseconds":250}},{"type":"basic","from":{"key_code":"t","modifiers":{"mandatory":["left_command","left_option"]}},"to":[{"shell_command":"echo hello"}]}]}"#)
        XCTAssertTrue(result.warnings.isEmpty)
        XCTAssertEqual(result.rules.count, 2)
        XCTAssertEqual(result.rules[0].alone.first?.stroke, Stroke(code: 49, modifiers: Modifiers.command))
        XCTAssertEqual(result.rules[0].aloneTimeout, 0.25)
        XCTAssertEqual(result.rules[0].actions.first?.lazy, true)
        XCTAssertEqual(result.rules[1].actions.first?.value, "echo hello")
    }
}
