public enum RuleContext {
    public static let focusVariable = "accessibility.focused_ui_element.role_string"

    public static func isAppCondition(_ condition: Condition) -> Bool {
        condition.type == "frontmost_application_if" || condition.type == "frontmost_application_unless"
    }

    public static func validFocusRole(_ role: String) -> Bool {
        role.hasPrefix("AX") && (3...255).contains(role.utf8.count) &&
            role != "AXUnknown" && role != "AXSecureTextField" &&
            role.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) ||
                (48...57).contains($0) || $0 == 95 }
    }

    public static func nonTextFocusRole(_ role: String) -> Bool {
        validFocusRole(role) && !role.hasPrefix("AXText") &&
            role != "AXComboBox" && role != "AXSearchField"
    }
}
