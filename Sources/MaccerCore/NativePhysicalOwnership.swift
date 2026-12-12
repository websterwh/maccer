/// Quartz exposes aggregate key codes, not a trustworthy per-device ID.
/// Track only ownership needed to avoid starting a remap halfway through
/// a physical gesture; never infer a physical device from event metadata.
public struct NativePhysicalOwnership {
    private var pressed: Set<Stroke> = []
    public init() {}

    public var isNeutral: Bool { pressed.isEmpty }

    /// False means repeat/duplicate, not a new physical down. A repeat
    /// whose down was missed still establishes ownership until release.
    @discardableResult
    public mutating func down(_ input: Stroke, repeat isRepeat: Bool = false) -> Bool {
        let key = Stroke(kind: input.kind, code: input.code)
        let inserted = pressed.insert(key).inserted
        // Each Quartz button-down starts a new gesture, including a tap
        // after the preceding release was lost. Only keys autorepeat.
        return input.kind == "mouse" || (inserted && !isRepeat)
    }

    @discardableResult
    public mutating func up(_ input: Stroke) -> Bool {
        pressed.remove(Stroke(kind: input.kind, code: input.code)) != nil
    }

    public mutating func reset() { pressed.removeAll(keepingCapacity: true) }

    public enum CommandTransition: Equatable { case down, up, duplicate, unrelated }

    /// Both Command sides share a generic flag. A second side must not be
    /// mistaken for an independent tap-alone shortcut.
    public static func commandTransition(code: UInt16, previous: UInt64, current: UInt64) -> CommandTransition {
        let side: UInt64
        switch code {
        case 55: side = 8
        case 54: side = 16
        default: return .unrelated
        }
        let wasDown = previous & side != 0
        let isDown = current & side != 0
        if wasDown == isDown { return .duplicate }
        return isDown ? .down : .up
    }

    public static func mayDeferCommand(code: UInt16, flags: UInt64, neutral: Bool) -> Bool {
        guard neutral else { return false }
        let other: UInt64
        switch code {
        case 55: other = 16
        case 54: other = 8
        default: return false
        }
        return flags & other == 0
    }
}
