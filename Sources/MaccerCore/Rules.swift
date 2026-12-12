import Foundation

public struct Stroke: Codable, Equatable, Hashable {
    public var kind: String
    public var code: UInt16
    public var modifiers: UInt64
    // Optional for backwards compatibility with v0.2 JSON.
    public var sides: UInt64?
    public init(kind: String = "key", code: UInt16 = 0, modifiers: UInt64 = 0, sides: UInt64? = nil) {
        self.kind = kind; self.code = code; self.modifiers = modifiers; self.sides = sides
    }
    public var label: String {
        let mods = [(Modifiers.control,"⌃"),(Modifiers.option,"⌥"),(Modifiers.shift,"⇧"),(Modifiers.command,"⌘"),(Modifiers.fn,"Fn "), (Modifiers.caps,"Caps ")]
        return mods.filter { modifiers & $0.0 != 0 }.map { $0.1 }.joined() +
            (kind == "mouse" ? (["Left click","Right click","Middle click"].indices.contains(Int(code)) ? ["Left click","Right click","Middle click"][Int(code)] : "Mouse \(code + 1)") : KeyCodes.label(code))
    }
}
public enum Modifiers {
    public static let caps: UInt64 = 1 << 16, shift: UInt64 = 1 << 17, control: UInt64 = 1 << 18, option: UInt64 = 1 << 19, command: UInt64 = 1 << 20, fn: UInt64 = 1 << 23
    public static let all = caps | shift | control | option | command | fn
    public static let sideMask: UInt64 = 0x207F
    public static func sides(_ names: [String]) -> UInt64 {
        let bits: [String: UInt64] = ["left_control":1,"right_control":0x2000,"left_shift":2,"right_shift":4,"left_command":8,"right_command":16,"left_option":32,"right_option":64]
        return names.reduce(0) { $0 | (bits[$1] ?? 0) }
    }
    public static func sideBits(for flags: UInt64) -> UInt64 {
        var result: UInt64 = 0
        if flags & control != 0 { result |= 0x2001 }
        if flags & shift != 0 { result |= 6 }
        if flags & command != 0 { result |= 24 }
        if flags & option != 0 { result |= 96 }
        return result
    }
    public static func mask(_ names: [String]) throws -> UInt64 {
        try names.reduce(0) { result, name in
            let base = name.replacingOccurrences(of: "left_", with: "").replacingOccurrences(of: "right_", with: "")
            guard let bit = ["caps_lock":caps,"shift":shift,"control":control,"option":option,"command":command,"fn":fn][base] else { throw RuleError.invalid("Unknown modifier: " + name) }
            return result | bit
        }
    }
}
public enum KeyCodes {
    public static let map: [String: UInt16] = [
        "a":0,"s":1,"d":2,"f":3,"h":4,"g":5,"z":6,"x":7,"c":8,"v":9,"b":11,"q":12,"w":13,"e":14,"r":15,"y":16,"t":17,
        "1":18,"2":19,"3":20,"4":21,"6":22,"5":23,"equal_sign":24,"9":25,"7":26,"hyphen":27,"8":28,"0":29,"close_bracket":30,"o":31,"u":32,"open_bracket":33,"i":34,"p":35,
        "return_or_enter":36,"l":37,"j":38,"quote":39,"k":40,"semicolon":41,"backslash":42,"comma":43,"slash":44,"n":45,"m":46,"period":47,"tab":48,"spacebar":49,"grave_accent_and_tilde":50,"delete_or_backspace":51,"escape":53,
        "right_command":54,"left_command":55,"left_shift":56,"caps_lock":57,"left_option":58,"left_control":59,"right_shift":60,"right_option":61,"right_control":62,"fn":63,
        "f17":64,"keypad_decimal_point":65,"keypad_asterisk":67,"keypad_plus":69,"keypad_num_lock":71,"keypad_slash":75,"keypad_enter":76,"keypad_hyphen":78,"f18":79,"f19":80,"keypad_equal_sign":81,"keypad_0":82,"keypad_1":83,"keypad_2":84,"keypad_3":85,"keypad_4":86,"keypad_5":87,"keypad_6":88,"keypad_7":89,"f20":90,"keypad_8":91,"keypad_9":92,
        "f5":96,"f6":97,"f7":98,"f3":99,"f8":100,"f9":101,"f11":103,"f13":105,"f16":106,"f14":107,"f10":109,"f12":111,"f15":113,"insert":114,"home":115,"page_up":116,"delete_forward":117,"f4":118,"end":119,"f2":120,"page_down":121,"f1":122,"left_arrow":123,"right_arrow":124,"down_arrow":125,"up_arrow":126,"print_screen":105
    ]
    public static func label(_ code: UInt16) -> String {
        if code == 105 { return "F13 / Print Screen" }
        return map.first(where: { $0.value == code })?.key.replacingOccurrences(of: "_", with: " ").capitalized ?? "Key \(code)"
    }
    public static func isModifier(_ code: UInt16) -> Bool { (54...63).contains(code) }
}
public struct Condition: Codable, Equatable {
    public var type: String
    public var bundles: [String] = []
    public var paths: [String] = []
    public var name: String = ""
    public var value: String = ""
    public init(type: String, bundles: [String] = [], paths: [String] = [], name: String = "", value: String = "") {
        self.type = type; self.bundles = bundles; self.paths = paths; self.name = name; self.value = value
    }
}
public struct Action: Codable, Equatable {
    public var kind: String
    public var stroke: Stroke?
    public var value: String = ""
    public var name: String = ""
    public var repeats: Bool = true
    public var lazy: Bool?
    public init(kind: String = "stroke", stroke: Stroke? = nil, value: String = "", name: String = "", repeats: Bool = true, lazy: Bool? = nil) {
        self.kind = kind; self.stroke = stroke; self.value = value; self.name = name; self.repeats = repeats; self.lazy = lazy
    }
    public var label: String { stroke?.label ?? (kind == "variable" ? "Set \(name) = \(value)" : kind == "shell" ? "Run shell command" : kind == "displaySleep" ? "Sleep display" : kind == "missionControl" ? "Mission Control" : "Open \(value)") }
}
public struct RemapRule: Codable, Identifiable, Equatable {
    public var id = UUID()
    public var title: String
    public var enabled = true
    public var category: String?
    public var categoryName: String { category ?? "Ungrouped" }
    public var input: Stroke
    public var optional: UInt64 = 0
    public var conditions: [Condition] = []
    public var actions: [Action]
    public var alone: [Action] = []
    public var aloneTimeout: Double = 1.0
    public init(title: String, input: Stroke, actions: [Action]) {
        self.title = title; self.input = input; self.actions = actions
    }
    public func matches(_ stroke: Stroke) -> Bool {
        enabled && input.kind == stroke.kind && input.code == stroke.code &&
        stroke.modifiers & input.modifiers == input.modifiers &&
        (stroke.sides ?? 0) & (input.sides ?? 0) == (input.sides ?? 0) &&
        stroke.modifiers & ~(input.modifiers | optional) == 0
    }
}
public enum RuleError: Error, LocalizedError {
    case invalid(String)
    public var errorDescription: String? { if case .invalid(let s) = self { return s }; return nil }
}
public struct ImportResult {
    public var rules: [RemapRule] = []
    public var warnings: [String] = []
}
/// Groups are stored in contiguous priority order. Repeated category names
/// are allowed so export never reorders existing overlapping shortcuts.
public struct RuleDocument: Codable {
    public struct Category: Codable {
        public var title: String
        public var rules: [RemapRule]
    }
    public var version = 1
    public var categories: [Category]
    public init(rules: [RemapRule]) {
        categories = []
        for rule in rules {
            let title = rule.categoryName
            var copy = rule
            copy.category = nil
            if categories.last?.title == title {
                categories[categories.count - 1].rules.append(copy)
            } else {
                categories.append(Category(title: title, rules: [copy]))
            }
        }
    }
    public var rules: [RemapRule] {
        categories.flatMap { group in
            group.rules.map { rule in
                var copy = rule; copy.category = group.title; return copy
            }
        }
    }
}

public enum RuleImporter {
    typealias Object = [String: Any]
    /// A standalone imported file is one category. Explicit multi-category
    /// Maccer backups retain all their categories; old flat arrays use the file name.
    public static func decodeFile(_ data: Data, filename: String) throws -> ImportResult {
        var result = try decode(data)
        let object = (try? JSONSerialization.jsonObject(with: data)) as? Object
        let fallback = filename.trimmingCharacters(in: .whitespacesAndNewlines)
        func usable(_ title: String?) -> String? {
            guard let name = title?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty, name != "Ungrouped" else { return nil }
            return name
        }
        let fileTitle = usable(object?["category"] as? String) ??
            usable(object?["title"] as? String) ??
            usable(object?["description"] as? String) ??
            usable(fallback) ?? "Imported rules"
        let explicitGroups = object?["categories"] is [Object]
        for index in result.rules.indices {
            if explicitGroups {
                if usable(result.rules[index].category) == nil {
                    result.rules[index].category = fileTitle
                }
            } else {
                result.rules[index].category = fileTitle
            }
        }
        return result
    }

    public static func decode(_ data: Data) throws -> ImportResult {
        let decoder = JSONDecoder()
        let nativeRules = (try? decoder.decode(RuleDocument.self, from: data))?.rules ??
            (try? decoder.decode([RemapRule].self, from: data))
        if let native = nativeRules {
            var result = ImportResult()
            for rule in native {
                do { try validate(rule); result.rules.append(rule) }
                catch { result.warnings.append(rule.title + ": " + error.localizedDescription) }
            }
            return result
        }
        guard let root = try JSONSerialization.jsonObject(with: data) as? Object else { throw RuleError.invalid("Expected a grouped JSON rule file or a Maccer rule array") }
        var groups: [(Object, String)] = []
        if let categories = root["categories"] as? [Object] {
            for category in categories {
                guard let title = category["title"] as? String, let rules = category["rules"] as? [Object] else {
                    throw RuleError.invalid("Malformed category")
                }
                groups += rules.map { ($0, title) }
            }
        } else if let rules = root["rules"] as? [Object] {
            let title = root["title"] as? String ?? "Imported rules"
            groups = rules.map { ($0, $0["category"] as? String ?? title) }
        } else if root["manipulators"] != nil {
            groups = [(root, root["category"] as? String ?? root["description"] as? String ?? "Imported rules")]
        } else { throw RuleError.invalid("No rules or manipulators found") }
        var result = ImportResult()
        for (group, category) in groups {
            let title = group["description"] as? String ?? "Imported rule"
            guard let list = group["manipulators"] as? [Object] else { result.warnings.append(title + ": missing manipulators"); continue }
            for m in list {
                let name = m["description"] as? String ?? title
                do {
                    var rule = try parse(m, name: name)
                    rule.category = category
                    try validate(rule)
                    result.rules.append(rule)
                } catch { result.warnings.append(name + ": " + error.localizedDescription) }
            }
        }
        return result
    }
    static func validate(_ r: RemapRule) throws {
        guard ["key","mouse"].contains(r.input.kind), r.input.kind != "mouse" || r.input.code < 32,
              !r.actions.isEmpty || !r.alone.isEmpty, r.aloneTimeout > 0 else { throw RuleError.invalid("Invalid input or empty actions") }
        if r.input.kind == "key" && KeyCodes.isModifier(r.input.code) {
            guard r.actions.count == 1, r.actions[0].stroke?.code == r.input.code, !r.alone.isEmpty else { throw RuleError.invalid("Standalone modifier replacement is unavailable in native mode") }
        }
        for c in r.conditions {
            guard ["frontmost_application_if","frontmost_application_unless","variable_if","variable_unless","focused_nontext"].contains(c.type) else { throw RuleError.invalid("Unsupported condition " + c.type) }
            for p in c.bundles + c.paths { _ = try NSRegularExpression(pattern: p) }
        }
        for a in r.actions + r.alone {
            switch a.kind {
            case "stroke":
                guard let s = a.stroke, ["key","mouse"].contains(s.kind), s.kind != "mouse" || s.code < 32 else { throw RuleError.invalid("Invalid output stroke") }
                if s.kind == "key" && KeyCodes.isModifier(s.code) && r.alone.isEmpty { throw RuleError.invalid("Modifier output is unavailable in native mode") }
            case "open", "shell": guard !a.value.isEmpty else { throw RuleError.invalid("Empty action") }
            case "displaySleep", "missionControl": break
            case "variable": guard !a.name.isEmpty else { throw RuleError.invalid("Empty variable name") }
            default: throw RuleError.invalid("Unknown action " + a.kind)
            }
        }
    }
    static func parse(_ m: Object, name: String) throws -> RemapRule {
        guard m["type"] as? String == "basic", let from = m["from"] as? Object, let to = m["to"] as? [Object],
              Set(m.keys).isSubset(of: ["type","description","from","to","conditions","to_if_alone","parameters"]) else { throw RuleError.invalid("Unsupported manipulator") }
        guard Set(from.keys).isSubset(of: ["key_code","pointing_button","modifiers"]) else { throw RuleError.invalid("Unsupported input") }
        let mods = from["modifiers"] as? Object ?? [:]
        let names = mods["mandatory"] as? [String] ?? []
        let required = try Modifiers.mask(names)
        let optional = mods["optional"] as? [String] ?? []
        var rule = RemapRule(title: name, input: try stroke(from, flags: required), actions: try to.map(action))
        let sides = Modifiers.sides(names)
        rule.input.sides = sides == 0 ? nil : sides
        rule.optional = optional.contains("any") ? Modifiers.all : try Modifiers.mask(optional)
        rule.conditions = try (m["conditions"] as? [Object] ?? []).map(condition)
        rule.alone = try (m["to_if_alone"] as? [Object] ?? []).map(action)
        if let p = m["parameters"] as? Object {
            guard Set(p.keys).isSubset(of: ["basic.to_if_alone_timeout_milliseconds"]) else { throw RuleError.invalid("Unsupported timing parameters") }
            rule.aloneTimeout = (p["basic.to_if_alone_timeout_milliseconds"] as? Double ?? 1000) / 1000
        }
        return rule
    }
    static func stroke(_ obj: Object, flags: UInt64) throws -> Stroke {
        if let key = obj["key_code"] as? String, let code = KeyCodes.map[key] { return Stroke(code: code, modifiers: flags) }
        if let b = obj["pointing_button"] as? String, b.hasPrefix("button"), let n = UInt16(b.dropFirst(6)), n > 0, n <= 32 { return Stroke(kind: "mouse", code: n-1, modifiers: flags) }
        throw RuleError.invalid("Unsupported key or button: " + String(describing: obj["key_code"] ?? obj["pointing_button"] ?? "?"))
    }
    static func action(_ o: Object) throws -> Action {
        guard Set(o.keys).isSubset(of: ["key_code","pointing_button","modifiers","repeat","lazy","apple_vendor_keyboard_key_code","shell_command","software_function","set_variable"]) else { throw RuleError.invalid("Unsupported action") }
        let repeats = o["repeat"] as? Bool ?? true
        let flags = try Modifiers.mask(o["modifiers"] as? [String] ?? [])
        if o["apple_vendor_keyboard_key_code"] as? String == "spotlight" { return Action(stroke: Stroke(code: 49, modifiers: Modifiers.command), repeats: false) }
        if o["key_code"] as? String == "mission_control" { return Action(kind: "missionControl", repeats: false) }
        if o["key_code"] as? String == "power", flags == Modifiers.control | Modifiers.shift { return Action(kind: "displaySleep", repeats: false) }
        if let shell = o["shell_command"] as? String { return Action(kind: "shell", value: shell, repeats: false) }
        if let software = o["software_function"] as? Object, let app = software["open_application"] as? Object, let id = app["bundle_identifier"] as? String { return Action(kind: "open", value: id, repeats: false) }
        if let v = o["set_variable"] as? Object, let n = v["name"] as? String, let value = v["value"] { return Action(kind: "variable", value: scalar(value), name: n, repeats: false) }
        var output = try stroke(o, flags: flags)
        let sides = Modifiers.sides(o["modifiers"] as? [String] ?? [])
        output.sides = sides == 0 ? nil : sides
        return Action(stroke: output, repeats: repeats, lazy: o["lazy"] as? Bool)
    }
    static func scalar(_ v: Any) -> String { (v as? String) ?? (v as? NSNumber)?.stringValue ?? String(describing: v) }
    static func condition(_ c: Object) throws -> Condition {
        let type = c["type"] as? String ?? ""
        switch type {
        case "frontmost_application_if","frontmost_application_unless":
            return Condition(type: type, bundles: c["bundle_identifiers"] as? [String] ?? [], paths: c["file_paths"] as? [String] ?? [])
        case "variable_if","variable_unless":
            guard let n = c["name"] as? String, let v = c["value"] else { throw RuleError.invalid("Malformed variable condition") }
            return Condition(type: type, name: n, value: scalar(v))
        case "expression_unless":
            if c["expression"] as? String == "accessibility.focused_ui_element.role_string like 'AXText*'" { return Condition(type: "focused_nontext") }
            fallthrough
        default: throw RuleError.invalid("Unsupported condition " + type)
        }
    }
}
