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
    func testArrowMetadataDoesNotPreventWindowsNavigation() throws {
        let result = try decode(#"{"manipulators":[{"type":"basic","from":{"key_code":"left_arrow","modifiers":{"mandatory":["control"],"optional":["caps_lock"]}},"to":[{"key_code":"left_arrow","modifiers":["left_option"]}]},{"type":"basic","from":{"key_code":"left_arrow","modifiers":{"mandatory":["option"],"optional":["caps_lock"]}},"to":[{"key_code":"open_bracket","modifiers":["left_command"]}]}]}"#)
        XCTAssertEqual(result.rules.count, 2)
        for code in UInt16(123)...UInt16(126) {
            let raw = KeyboardEventFlags.encoded(Modifiers.control | Modifiers.shift, keyCode: code)
            XCTAssertEqual(raw, Modifiers.control | Modifiers.shift | Modifiers.fn | KeyboardEventFlags.numericPad)
            XCTAssertEqual(KeyboardEventFlags.logical(raw, keyCode: code, physicalFnDown: false), Modifiers.control | Modifiers.shift)
            XCTAssertEqual(KeyboardEventFlags.logical(raw, keyCode: code, physicalFnDown: true), Modifiers.control | Modifiers.shift | Modifiers.fn)
        }
        for (rule, modifier) in zip(result.rules, [Modifiers.control, Modifiers.option]) {
            let raw = KeyboardEventFlags.encoded(modifier, keyCode: 123)
            let flags = KeyboardEventFlags.logical(raw, keyCode: 123, physicalFnDown: false)
            XCTAssertTrue(rule.matches(Stroke(code: 123, modifiers: flags & Modifiers.all)))
            XCTAssertFalse(rule.matches(Stroke(code: 123, modifiers: (flags | Modifiers.fn) & Modifiers.all)))
            let output = try XCTUnwrap(rule.actions.first?.stroke)
            let target = ModifierTransition.normalized(output.modifiers | (output.sides ?? 0))
            XCTAssertFalse(ModifierTransition.steps(from: flags, to: target).contains { $0.code == 63 })
            let encoded = KeyboardEventFlags.encoded(target, keyCode: output.code)
            XCTAssertEqual(encoded & Modifiers.fn != 0, output.code == 123)
            XCTAssertEqual(encoded & KeyboardEventFlags.numericPad != 0, output.code == 123)
        }
        XCTAssertEqual(KeyboardEventFlags.logical(Modifiers.fn | Modifiers.control, keyCode: 8, physicalFnDown: false), Modifiers.fn | Modifiers.control)
    }
    func testForwardDeleteMetadataAndFinderRules() throws {
        let result = try decode(#"{"manipulators":[{"type":"basic","from":{"key_code":"delete_forward","modifiers":{"mandatory":["shift"]}},"to":[{"key_code":"delete_or_backspace","modifiers":["left_command","left_option"]}],"conditions":[{"type":"frontmost_application_if","bundle_identifiers":["^com[.]apple[.]finder$"]}]},{"type":"basic","from":{"key_code":"delete_forward","modifiers":{"optional":["caps_lock"]}},"to":[{"key_code":"delete_or_backspace","modifiers":["left_command"]}],"conditions":[{"type":"frontmost_application_if","bundle_identifiers":["^com[.]apple[.]finder$"]},{"type":"expression_unless","expression":"accessibility.focused_ui_element.role_string like 'AXText*'"}]},{"type":"basic","from":{"key_code":"delete_forward","modifiers":{"mandatory":["control"],"optional":["caps_lock"]}},"to":[{"key_code":"delete_forward","modifiers":["left_option"]}]}]}"#)
        XCTAssertTrue(result.warnings.isEmpty)
        XCTAssertEqual(result.rules.count, 3)
        for (rule, modifier) in zip(result.rules, [Modifiers.shift, 0, Modifiers.control]) {
            let flags = KeyboardEventFlags.logical(Modifiers.fn | modifier, keyCode: 117, physicalFnDown: false)
            let stroke = Stroke(code: 117, modifiers: flags & Modifiers.all)
            XCTAssertTrue(CompiledRule(rule).matches(stroke, bundle: "com.apple.finder", path: "", variable: { _ in "AXOutline" }))
            XCTAssertFalse(rule.matches(Stroke(code: 117, modifiers: flags | Modifiers.fn)))
            let output = try XCTUnwrap(rule.actions.first?.stroke)
            let target = ModifierTransition.normalized(output.modifiers | (output.sides ?? 0))
            XCTAssertFalse(ModifierTransition.steps(from: flags, to: target).contains { $0.code == 63 })
            let encoded = KeyboardEventFlags.encoded(target, keyCode: output.code)
            XCTAssertEqual(encoded & Modifiers.fn != 0, output.code == 117)
            XCTAssertEqual(encoded & KeyboardEventFlags.numericPad, 0)
        }
        let delete = CompiledRule(result.rules[1])
        XCTAssertFalse(delete.matches(Stroke(code: 117), bundle: "com.apple.finder", path: "", variable: { _ in "AXTextField" }))
        XCTAssertFalse(delete.matches(Stroke(code: 117), bundle: "org.mozilla.firefox", path: "", variable: { _ in "AXOutline" }))
    }
    func testFunctionKeyMetadataDoesNotChangePhysicalFnOrBackspace() {
        for code in [UInt16(96), 114, 115, 116, 117, 119, 121, 122] {
            let flags = KeyboardEventFlags.encoded(Modifiers.shift, keyCode: code)
            XCTAssertEqual(flags, Modifiers.shift | Modifiers.fn)
            XCTAssertEqual(KeyboardEventFlags.logical(flags, keyCode: code, physicalFnDown: false), Modifiers.shift)
            XCTAssertEqual(KeyboardEventFlags.logical(flags, keyCode: code, physicalFnDown: true), flags)
        }
        XCTAssertEqual(KeyboardEventFlags.encoded(Modifiers.option, keyCode: 51), Modifiers.option)
        XCTAssertEqual(KeyboardEventFlags.logical(Modifiers.fn | Modifiers.control, keyCode: 51, physicalFnDown: true), Modifiers.fn | Modifiers.control)
        XCTAssertFalse(KeyboardEventFlags.isFunctionKey(63))
        XCTAssertFalse(KeyboardEventFlags.isFunctionKey(82))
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

    func testOrderedMatcherSkipsInapplicableFocusQueryAndRetainsPriority() {
        let input = Stroke(code: 0, modifiers: Modifiers.control)
        var scoped = RemapRule(title: "Finder only", input: input, actions: [Action(stroke: Stroke(code: 11))])
        scoped.conditions = [Condition(type: "focused_nontext"),
                             Condition(type: "frontmost_application_if", bundles: ["^com[.]apple[.]finder$"])]
        let fallback = RemapRule(title: "Fallback", input: input, actions: [Action(stroke: Stroke(code: 0, modifiers: Modifiers.command))])
        let matcher = OrderedRuleMatcher([scoped, fallback])
        let browser = matcher.resolve(input, bundle: "org.mozilla.firefox", path: "") { _ in
            XCTFail("focus queried for an inapplicable application")
            return nil
        }
        if case .matched(let rule) = browser { XCTAssertEqual(rule.id, fallback.id) } else { XCTFail("expected fallback") }
        if case .matched(let rule) = matcher.resolve(input, bundle: "com.apple.finder", path: "", variable: { _ in "AXOutline" }) {
            XCTAssertEqual(rule.id, scoped.id)
        } else { XCTFail("expected first rule") }
    }

    func testUnavailableFocusShadowsLaterRulesAndNegativeConditions() {
        let input = Stroke(code: 51, modifiers: Modifiers.shift)
        var guarded = RemapRule(title: "Guarded", input: input, actions: [Action(stroke: Stroke(code: 117))])
        guarded.conditions = [Condition(type: "variable_unless", name: HIDUserActionPolicy.focusVariable, value: "AXTextField")]
        let fallback = RemapRule(title: "Fallback", input: input, actions: [Action(stroke: Stroke(code: 51))])
        let matcher = OrderedRuleMatcher([guarded, fallback])
        if case .unavailable = matcher.resolve(input, bundle: "com.apple.finder", path: "", variable: { _ in nil }) {} else {
            XCTFail("missing focus must not satisfy variable_unless or expose a later rule")
        }
        if case .matched(let rule) = matcher.resolve(input, bundle: "com.apple.finder", path: "", variable: { _ in "AXTextField" }) {
            XCTAssertEqual(rule.id, fallback.id)
        } else { XCTFail("known nonmatching condition must permit fallback") }
    }

    func testOrderedMatcherReadsVariableOncePerEventAndRequiresPath() {
        let input = Stroke(code: 51)
        var first = RemapRule(title: "First", input: input, actions: [Action(stroke: Stroke(code: 117))])
        first.conditions = [Condition(type: "variable_if", name: "state", value: "1")]
        var second = first
        second.id = UUID()
        second.conditions = [Condition(type: "variable_unless", name: "state", value: "1"),
                             Condition(type: "variable_if", name: "state", value: "0")]
        let matcher = OrderedRuleMatcher([first, second])
        var reads = 0
        let result = matcher.resolve(input, bundle: "com.apple.finder", path: "") { _ in
            reads += 1
            return "0"
        }
        if case .matched(let rule) = result { XCTAssertEqual(rule.id, second.id) } else { XCTFail("expected second rule") }
        XCTAssertEqual(reads, 1)
        first.conditions = [Condition(type: "frontmost_application_unless", paths: ["Finder[.]app"])]
        let pathMatcher = OrderedRuleMatcher([first, second])
        XCTAssertTrue(pathMatcher.needsPath(for: input))
        if case .unavailable = pathMatcher.resolve(input, bundle: "com.apple.finder", path: "", variable: { _ in "0" }) {} else {
            XCTFail("missing path must fail closed")
        }
    }
}
