/// Quartz uses the function and numeric-pad flags as arrow-key metadata,
/// even when the physical Fn key is not held. Keep this metadata separate
/// from the modifiers used for matching and synthetic modifier transitions.
public enum KeyboardEventFlags {
    public static let numericPad: UInt64 = 1 << 21

    public static func isArrow(_ code: UInt16) -> Bool { (123...126).contains(code) }

    public static func logical(_ flags: UInt64, keyCode: UInt16, physicalFnDown: Bool) -> UInt64 {
        guard isArrow(keyCode) else { return flags }
        var result = flags & ~numericPad
        if !physicalFnDown { result &= ~Modifiers.fn }
        return result
    }

    public static func encoded(_ flags: UInt64, keyCode: UInt16) -> UInt64 {
        isArrow(keyCode) ? flags | numericPad | Modifiers.fn : flags
    }
}
