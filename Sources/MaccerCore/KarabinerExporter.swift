import Foundation

/// Exports an enabled Maccer rule set as a Karabiner complex-modifications
/// asset. No keyboard events are read, stored or injected by the exporter.
public enum KarabinerExporter {
    private typealias Object = [String: Any]

    public struct Export {
        public let data: Data
        public let omitted: [String]
    }

    public static func encode(_ rules: [RemapRule], scope: ApplicationScope? = nil) throws -> Export {
        var groups: [Object] = []
        var omitted: [String] = []
        for rule in rules where rule.enabled {
            let m: Object
            do { m = try manipulator(rule) }
            catch { omitted.append(rule.title + ": " + error.localizedDescription); continue }
            // Keep contiguous groups and first-match order.
            if let last = groups.indices.last, groups[last]["description"] as? String == rule.categoryName {
                var entries = groups[last]["manipulators"] as? [Object] ?? []
                entries.append(m)
                groups[last]["manipulators"] = entries
            } else {
                groups.append(["description": rule.categoryName, "manipulators": [m]])
            }
        }
        if let scope, scope.systemWide || !scope.identifiers.isEmpty {
            var r = RemapRule(title: "Maccer Ctrl-click", input: Stroke(kind: "mouse", code: 0, modifiers: Modifiers.control),
                              actions: [Action(stroke: Stroke(kind: "mouse", code: 0, modifiers: Modifiers.command))])
            r.optional = Modifiers.shift | Modifiers.caps | Modifiers.fn
            if !scope.systemWide {
                r.conditions = [Condition(type: "frontmost_application_if", bundles: scope.identifiers.sorted().map { "^" + NSRegularExpression.escapedPattern(for: $0) + "$" })]
            }
            groups.append(["description": "Maccer legacy Ctrl-click", "manipulators": [try manipulator(r)]])
        }
        guard !groups.isEmpty else { throw RuleError.invalid("No enabled rules to export.") }
        return Export(data: try JSONSerialization.data(withJSONObject: ["title": "Maccer hardware compatibility", "rules": groups], options: [.prettyPrinted, .sortedKeys]), omitted: omitted)
    }

    private static func modifiers(_ mask: UInt64, sides: UInt64 = 0) throws -> [String] {
        guard mask & ~Modifiers.all == 0, sides & ~Modifiers.sideMask == 0,
              sides & ~Modifiers.sideBits(for: mask) == 0 else { throw RuleError.invalid("Unsupported modifier flags") }
        var result: [String] = []
        let entries: [(UInt64, String, UInt64, UInt64)] = [
            (Modifiers.control, "control", 1, 0x2000), (Modifiers.shift, "shift", 2, 4),
            (Modifiers.command, "command", 8, 16), (Modifiers.option, "option", 32, 64),
            (Modifiers.caps, "caps_lock", 0, 0), (Modifiers.fn, "fn", 0, 0)
        ]
        for (flag, name, left, right) in entries where mask & flag != 0 {
            if sides & left != 0 { result.append("left_" + name) }
            if sides & right != 0 { result.append("right_" + name) }
            if sides & (left | right) == 0 { result.append(name) }
        }
        return result
    }

    private static func stroke(_ stroke: Stroke) throws -> Object {
        if stroke.kind == "mouse", stroke.code < 32 { return ["pointing_button": "button\(Int(stroke.code) + 1)"] }
        guard stroke.kind == "key" else { throw RuleError.invalid("Unsupported stroke") }
        let names = KeyCodes.map.filter { $0.value == stroke.code }.keys.sorted()
        guard let key = names.first else { throw RuleError.invalid("Unsupported key code \(stroke.code)") }
        return ["key_code": key]
    }

    // Maccer's native format represents variables as strings. Preserve
    // known integer variables as numbers; do not guess arbitrary types.
    private static func scalar(_ value: String) -> Any {
        if let n = Int(value), String(n) == value { return n }
        return value
    }

    private static func action(_ a: Action) throws -> Object {
        var o: Object
        switch a.kind {
        case "stroke":
            guard let s = a.stroke else { throw RuleError.invalid("Missing output stroke") }
            o = try stroke(s)
            let mods = try modifiers(s.modifiers, sides: s.sides ?? 0)
            if !mods.isEmpty { o["modifiers"] = mods }
            if !a.repeats { o["repeat"] = false }
            if let lazy = a.lazy { o["lazy"] = lazy }
        case "shell": o = ["shell_command": a.value]
        case "open": o = ["software_function": ["open_application": ["bundle_identifier": a.value]]]
        case "missionControl": o = ["shell_command": "/usr/bin/open -a '/System/Applications/Mission Control.app'"]
        case "displaySleep": o = ["shell_command": "/usr/bin/pmset displaysleepnow"]
        case "variable": o = ["set_variable": ["name": a.name, "value": scalar(a.value)]]
        default: throw RuleError.invalid("Unsupported action \(a.kind)")
        }
        return o
    }

    private static func condition(_ c: Condition) throws -> Object {
        switch c.type {
        case "frontmost_application_if", "frontmost_application_unless":
            var o: Object = ["type": c.type]
            if !c.bundles.isEmpty { o["bundle_identifiers"] = c.bundles }
            if !c.paths.isEmpty { o["file_paths"] = c.paths }
            return o
        case "variable_if", "variable_unless":
            return ["type": c.type, "name": c.name, "value": scalar(c.value)]
        case "focused_nontext":
            // The native engine also checks accessibility availability and
            // writable selected text. Never silently weaken that safeguard.
            throw RuleError.invalid("Maccer's editable-field safeguard requires manual review in Karabiner")
        default: throw RuleError.invalid("Unsupported condition \(c.type)")
        }
    }

    private static func manipulator(_ r: RemapRule) throws -> Object {
        try RuleImporter.validate(r)
        var from = try stroke(r.input)
        var mods: Object = [:]
        let mandatory = try modifiers(r.input.modifiers, sides: r.input.sides ?? 0)
        let optional = r.optional == Modifiers.all ? ["any"] : try modifiers(r.optional)
        if !mandatory.isEmpty { mods["mandatory"] = mandatory }
        if !optional.isEmpty { mods["optional"] = optional }
        if !mods.isEmpty { from["modifiers"] = mods }
        var result: Object = ["type": "basic", "description": r.title, "from": from, "to": try r.actions.map(action)]
        if !r.conditions.isEmpty { result["conditions"] = try r.conditions.map(condition) }
        if !r.alone.isEmpty {
            result["to_if_alone"] = try r.alone.map(action)
            guard r.aloneTimeout.isFinite, r.aloneTimeout > 0, r.aloneTimeout <= 3600 else { throw RuleError.invalid("Unsupported tap timeout") }
            result["parameters"] = ["basic.to_if_alone_timeout_milliseconds": Int((r.aloneTimeout * 1000).rounded())]
        }
        return result
    }
}
