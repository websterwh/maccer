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
    public func matches(_ stroke: Stroke, bundle: String, path: String, variable: (String) -> String) -> Bool {
        guard rule.matches(stroke) else { return false }
        func matches(_ regex: NSRegularExpression, _ s: String) -> Bool {
            regex.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
        }
        for (i,c) in rule.conditions.enumerated() {
            switch c.type {
            case "frontmost_application_if","frontmost_application_unless":
                let found = regexes[i].0.contains { matches($0,bundle) } || regexes[i].1.contains { matches($0,path) }
                if found != (c.type == "frontmost_application_if") { return false }
            case "variable_if","variable_unless":
                if (variable(c.name) == c.value) != (c.type == "variable_if") { return false }
            case "focused_nontext":
                let role = variable("accessibility.focused_ui_element.role_string")
                if role == "0" || role.isEmpty || role.hasPrefix("AXText") { return false }
            default: return false
            }
        }
        return true
    }
}

/// Ordered, event-local matching for the native backend. App conditions are
/// checked before expensive focus/variable lookups. An unavailable variable
/// is not a value that can satisfy a negative condition or expose a later
/// rule. No application or focus results are cached across events.
public struct OrderedRuleMatcher {
    public enum Resolution {
        case matched(RemapRule)
        case noMatch
        case unavailable
    }
    private struct Candidate {
        let full: CompiledRule
        let appOnly: CompiledRule
        let needsPath: Bool
        init(_ rule: RemapRule) {
            full = CompiledRule(rule)
            var appRule = rule
            appRule.conditions = rule.conditions.filter(HIDUserActionPolicy.isAppCondition)
            appOnly = CompiledRule(appRule)
            needsPath = rule.conditions.contains { !$0.paths.isEmpty }
        }
    }

    private let index: [Stroke: [Candidate]]
    private let pathKeys: Set<Stroke>

    public init(_ rules: [RemapRule]) {
        index = Dictionary(grouping: rules.filter(\.enabled).map(Candidate.init)) {
            Stroke(kind: $0.full.rule.input.kind, code: $0.full.rule.input.code)
        }
        pathKeys = Set(index.compactMap { key, candidates in
            candidates.contains(where: \.needsPath) ? key : nil
        })
    }

    private func key(_ input: Stroke) -> Stroke { Stroke(kind: input.kind, code: input.code) }
    public func hasRules(for input: Stroke) -> Bool { index[key(input)] != nil }
    public func needsPath(for input: Stroke) -> Bool { pathKeys.contains(key(input)) }
    public func couldMatch(_ input: Stroke) -> Bool {
        index[key(input)]?.contains { $0.full.rule.matches(input) } == true
    }

    public func resolve(_ input: Stroke, bundle: String, path: String,
                        guardedFocus: ((RemapRule) -> String?)? = nil,
                        variable: (String) -> String?) -> Resolution {
        var cache: [String: String] = [:]
        for candidate in index[key(input)] ?? [] where candidate.full.rule.matches(input) {
            if candidate.needsPath && path.isEmpty { return .unavailable }
            guard candidate.appOnly.matches(input, bundle: bundle, path: path, variable: { _ in "0" }) else { continue }
            // A selection-sensitive action must have its own fresh authority,
            // even if an earlier candidate already queried the focus role.
            // Failure cannot expose a lower-priority rule.
            let guardedRole: String?
            if let guardedFocus, HIDFinderDeletionPolicy.supports(candidate.full.rule) {
                guard let role = guardedFocus(candidate.full.rule),
                      HIDUserActionPolicy.validFocusRole(role) else { return .unavailable }
                guardedRole = role
            } else { guardedRole = nil }
            var unavailable = false
            let matched = candidate.full.matches(input, bundle: bundle, path: path) { name in
                if name == HIDUserActionPolicy.focusVariable, let guardedRole { return guardedRole }
                if let value = cache[name] { return value }
                guard !unavailable, let value = variable(name) else {
                    unavailable = true
                    return "0"
                }
                cache[name] = value
                return value
            }
            if unavailable { return .unavailable }
            if matched { return .matched(candidate.full.rule) }
        }
        return .noMatch
    }
}
