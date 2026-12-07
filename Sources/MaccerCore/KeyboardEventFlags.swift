/// AppKit/Quartz attach function-key metadata to navigation and F-keys,
/// independently of the physical Fn key. Arrow keys also carry numeric-pad
/// metadata. Separate these flags from actual held modifiers for remapping.
public enum KeyboardEventFlags {
    public static let numericPad: UInt64 = 1 << 21

    public static func isArrow(_ code: UInt16) -> Bool { (123...126).contains(code) }

    public static func isFunctionKey(_ code: UInt16) -> Bool {
        switch code {
        // F1–F20, Help/Insert, Home, Page Up, Forward Delete, End, Page Down, arrows.
        case 64, 79, 80, 90, 96...101, 103, 105...107, 109, 111, 113...126:
            return true
        default:
            return false
        }
    }

    public static func logical(_ flags: UInt64, keyCode: UInt16, physicalFnDown: Bool) -> UInt64 {
        guard isFunctionKey(keyCode) else { return flags }
        var result = flags
        if isArrow(keyCode) { result &= ~numericPad }
        if !physicalFnDown { result &= ~Modifiers.fn }
        return result
    }

    public static func encoded(_ flags: UInt64, keyCode: UInt16) -> UInt64 {
        var result = flags
        if isFunctionKey(keyCode) { result |= Modifiers.fn }
        if isArrow(keyCode) { result |= numericPad }
        return result
    }
}
