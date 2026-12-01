import Foundation

/// Regexes are compiled once on configuration changes, not in the event callback.
public struct CompiledRule {
    public let rule: RemapRule
    private let regexes: [([NSRegularExpression], [NSRegularExpression])]
    public init(_ rule: RemapRule) {
        self.rule = rule
        regexes = rule.conditions.map { c in
            (c.bundles.compactMap { try? NSRegularExpression(pattern: $0) },
             c.paths.compactMap { try? NSRegularExpression(pattern: $0) })
        }
    }
    public func matches(_ stroke: Stroke, bundle: String, path: String, rejection: ((String) -> Void)? = nil, variable: (String) -> String) -> Bool {
        guard rule.matches(stroke) else { rejection?("input/modifier mismatch"); return false }
        func matches(_ regex: NSRegularExpression, _ s: String) -> Bool {
            regex.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
        }
        for (i,c) in rule.conditions.enumerated() {
            switch c.type {
            case "frontmost_application_if","frontmost_application_unless":
                let found = regexes[i].0.contains { matches($0,bundle) } || regexes[i].1.contains { matches($0,path) }
                if found != (c.type == "frontmost_application_if") { rejection?("app condition " + c.type); return false }
            case "variable_if","variable_unless":
                if (variable(c.name) == c.value) != (c.type == "variable_if") { rejection?("variable condition " + c.type); return false }
            case "focused_nontext":
                let role = variable("accessibility.focused_ui_element.role_string")
                if role == "0" || role.isEmpty || role.hasPrefix("AXText") { rejection?("focus condition: " + (role.hasPrefix("AXText") ? "text" : "unavailable")); return false }
            default: return false
            }
        }
        return true
    }
}
