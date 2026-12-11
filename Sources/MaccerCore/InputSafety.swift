import Foundation

/// Rules for starting and resuming an input backend. A neutral input state
/// prevents a new tap from seeing the second half of an existing gesture.
public enum InputSafety {
    /// Do not begin a synthetic action after slow foreground/focus lookup.
    public static func withinCallbackBudget(elapsed: TimeInterval) -> Bool {
        elapsed.isFinite && elapsed >= 0 && elapsed <= 0.080
    }
    public static func excludedApplication(_ bundle: String?) -> Bool {
        guard let bundle, !bundle.isEmpty else { return true }
        return ["com.websterwh.maccer", "com.apple.systempreferences",
                "com.apple.SecurityAgent", "com.apple.loginwindow",
                "com.apple.CoreServicesUIAgent", "com.apple.UserNotificationCenter"].contains(bundle)
    }

    public static func mayActivate(bundle: String?, modifiers: UInt64,
                                   buttonDown: Bool, keyDown: Bool,
                                   secureInput: Bool, menuTracking: Bool) -> Bool {
        !excludedApplication(bundle) && !secureInput && !menuTracking &&
        !buttonDown && !keyDown &&
        modifiers & (Modifiers.control | Modifiers.shift | Modifiers.command | Modifiers.option | Modifiers.fn) == 0
    }

    public static func needsSyntheticRelease(input: Stroke, output: Stroke) -> Bool {
        input.kind != output.kind || input.code != output.code
    }
}
