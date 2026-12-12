import Foundation

/// Regexes are compiled once on configuration changes, not in the event callback.
public struct CompiledRule {
    public let rule: RemapRule
    /// The imported rules overwhelmingly use anchored ASCII bundle literals
    /// and prefixes. Match those directly rather than invoking ICU twice per
    /// candidate. Keep the exact regex fallback for every other pattern and
    /// for non-ASCII/line-break input (including ICU's end-anchor semantics).
    private struct Pattern {
        let regex: NSRegularExpression
        let literal: String?
        let exact: Bool

        init?(_ source: String) {
            guard let regex = try? NSRegularExpression(pattern: source) else { return nil }
            self.regex = regex
            exact = source.hasSuffix("$")
            var bytes = Array(source.utf8)
            if bytes.first == 94 { // ^
                bytes.removeFirst()
                if exact { bytes.removeLast() }
                var result: [UInt8] = []
                var i = 0
                while i < bytes.count {
                    let b = bytes[i]
                    if b == 92, i + 1 < bytes.count, bytes[i + 1] == 46 {
                        result.append(46); i += 2; continue
                    }
                    if b == 91, i + 2 < bytes.count, bytes[i + 1] == 46, bytes[i + 2] == 93 {
                        result.append(46); i += 3; continue
                    }
                    guard (65...90).contains(b) || (97...122).contains(b) ||
                          (48...57).contains(b) || b == 45 || b == 95 else {
                        literal = nil; return
                    }
                    result.append(b); i += 1
                }
                literal = result.isEmpty ? nil : String(decoding: result, as: UTF8.self)
            } else {
                literal = nil
            }
        }

        func matches(_ value: String, literalSafe: Bool) -> Bool {
            if literalSafe, let literal {
                return exact ? value == literal : value.hasPrefix(literal)
            }
            return regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil
        }
    }
    private let regexes: [([Pattern], [Pattern])]
    public let validPatterns: Bool

    private static func literalSafe(_ value: String) -> Bool {
        value.utf8.allSatisfy { (32...126).contains($0) }
    }
    public init(_ rule: RemapRule) {
        self.rule = rule
        let compiled = rule.conditions.map { c in
            (c.bundles.compactMap(Pattern.init), c.paths.compactMap(Pattern.init))
        }
        regexes = compiled
        validPatterns = zip(rule.conditions, compiled).allSatisfy { condition, patterns in
            condition.bundles.count == patterns.0.count && condition.paths.count == patterns.1.count
        }
    }
    public func matches(_ stroke: Stroke, bundle: String, path: String, variable: (String) -> String) -> Bool {
        guard rule.matches(stroke), applicationMatches(bundle: bundle, path: path) else { return false }
        return remainingConditionsMatch(variable: variable)
    }

    /// Separate app predicates from variables so first-match routing can
    /// reject inapplicable apps without querying focus or repeating regexes.
    public func applicationMatches(bundle: String, path: String) -> Bool {
        guard validPatterns else { return false }
        let safeBundle = Self.literalSafe(bundle), safePath = Self.literalSafe(path)
        for (i,c) in rule.conditions.enumerated() {
            guard HIDUserActionPolicy.isAppCondition(c) else { continue }
            let found = regexes[i].0.contains { $0.matches(bundle, literalSafe: safeBundle) } ||
                        regexes[i].1.contains { $0.matches(path, literalSafe: safePath) }
            if found != (c.type == "frontmost_application_if") { return false }
        }
        return true
    }

    public func remainingConditionsMatch(variable: (String) -> String) -> Bool {
        guard validPatterns else { return false }
        for c in rule.conditions {
            switch c.type {
            case "frontmost_application_if","frontmost_application_unless":
                continue
            case "variable_if","variable_unless":
                if (variable(c.name) == c.value) != (c.type == "variable_if") { return false }
            case "focused_nontext":
                let role = variable("accessibility.focused_ui_element.role_string")
                if !HIDUserActionPolicy.nonTextFocusRole(role) { return false }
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
        let needsPath: Bool
        init(_ rule: RemapRule) {
            full = CompiledRule(rule)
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
            guard candidate.full.validPatterns else { return .unavailable }
            if candidate.needsPath && path.isEmpty { return .unavailable }
            guard candidate.full.applicationMatches(bundle: bundle, path: path) else { continue }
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
            let matched = candidate.full.remainingConditionsMatch { name in
                if name == HIDUserActionPolicy.focusVariable, let guardedRole { return guardedRole }
                if let value = cache[name] { return value }
                guard !unavailable, let value = variable(name) else {
                    unavailable = true
                    return "0"
                }
                if name == HIDUserActionPolicy.focusVariable && !HIDUserActionPolicy.validFocusRole(value) {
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
