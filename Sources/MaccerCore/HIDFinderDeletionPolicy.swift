import Foundation

/// Recognize the exact imported permanent-delete action, not a substring,
/// title, arbitrary script, or untrusted executable argument. The GUI-side
/// implementation operates on verified Finder selection URLs instead of
/// interpreting newline-delimited filenames in a shell.
public enum HIDFinderDeletionPolicy {
    public static let importedCommand = #"osascript -e 'tell application "Finder"' -e 'set out to ""' -e 'repeat with i in (get selection)' -e 'set out to out & POSIX path of (i as alias) & linefeed' -e 'end repeat' -e 'end tell' -e 'return out' | while IFS= read -r p; do case "$p" in ""|/|"$HOME"|"$HOME/") continue;; esac; rm -rf -- "$p"; done"#

    public static func supports(_ rule: RemapRule) -> Bool {
        guard rule.enabled, rule.input.kind == "key", [51, 117].contains(rule.input.code),
              rule.input.modifiers == Modifiers.shift, (rule.input.sides ?? 0) == 0,
              rule.optional & ~Modifiers.caps == 0, rule.alone.isEmpty,
              rule.actions.count == 1, let action = rule.actions.first,
              action.kind == "shell", action.stroke == nil, !action.repeats, action.lazy != true,
              action.value == importedCommand else { return false }
        // Require every original safeguard. Additional or modified
        // conditions require a separately implemented authorization policy.
        let expected: [Condition] = [
            Condition(type: "frontmost_application_if", bundles: [#"^com\.apple\.finder$"#]),
            Condition(type: "variable_unless", name: HIDUserActionPolicy.focusVariable, value: "0"),
            Condition(type: "variable_unless", name: HIDUserActionPolicy.focusVariable, value: ""),
            Condition(type: "focused_nontext")
        ]
        return rule.conditions.count == expected.count &&
            expected.allSatisfy { rule.conditions.contains($0) }
    }
}
