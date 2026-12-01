import Foundation

/// Temporary synthetic context generator. Never uses running applications or
/// user data. Regex-derived candidates are always verified by the real matcher.
public struct SelfTestContext {
    public let bundle: String
    public let path: String
    public let values: [String: String]
    public init(bundle: String, path: String, values: [String: String]) {
        self.bundle = bundle; self.path = path; self.values = values
    }

    public static func find(for rule: RemapRule) -> SelfTestContext? {
        let role = "accessibility.focused_ui_element.role_string"
        var values: [String: String] = [role: "AXOutline"]
        for condition in rule.conditions where condition.type == "variable_if" {
            values[condition.name] = condition.value
        }
        for condition in rule.conditions where condition.type == "variable_unless" {
            if (values[condition.name] ?? "0") == condition.value {
                values[condition.name] = condition.value == "0" ? "1" : "0"
            }
        }
        func candidate(_ pattern: String) -> String {
            var result = pattern
            if result.hasPrefix("^") { result.removeFirst() }
            if result.hasSuffix("$") { result.removeLast() }
            return result.replacingOccurrences(of: "\\.", with: ".").replacingOccurrences(of: ".*", with: "Example")
        }
        var bundles = ["org.mozilla.nightly", "com.apple.finder", "net.kovidgoyal.kitty", "com.apple.Terminal", "com.apple.TextEdit", "com.google.Chrome", "com.example.selftest"]
        var paths = ["/Applications/Example.app", "/System/Applications/TextEdit.app", "/Applications/kitty.app"]
        for condition in rule.conditions where condition.type == "frontmost_application_if" {
            bundles.insert(contentsOf: condition.bundles.map(candidate), at: 0)
            paths.insert(contentsOf: condition.paths.map(candidate), at: 0)
        }
        let compiled = CompiledRule(rule)
        for bundle in bundles where bundle != "com.websterwh.maccer" {
            for path in paths {
                if compiled.matches(rule.input, bundle: bundle, path: path, variable: { values[$0] ?? "0" }) {
                    return SelfTestContext(bundle: bundle, path: path, values: values)
                }
            }
        }
        return nil
    }
}
