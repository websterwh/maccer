import Foundation

/// Explicit modifier changes around a generated keyboard event. Preserve the
/// physical flags after each event; never leave a synthetic modifier held.
public enum ModifierTransition {
    public struct Step: Equatable {
        public let code: UInt16
        public let flags: UInt64
    }
    private static let keys: [(UInt16, UInt64, UInt64)] = [
        (59, Modifiers.control, 1), (62, Modifiers.control, 0x2000),
        (56, Modifiers.shift, 2), (60, Modifiers.shift, 4),
        (58, Modifiers.option, 32), (61, Modifiers.option, 64),
        (55, Modifiers.command, 8), (54, Modifiers.command, 16)
    ]

    /// A generic modifier with no specified side uses its currently held side,
    /// or the left key when neither side is held.
    public static func normalized(_ flags: UInt64, preferring current: UInt64 = 0) -> UInt64 {
        var result = flags
        for flag in [Modifiers.control, Modifiers.shift, Modifiers.option, Modifiers.command] {
            let sides = Modifiers.sideBits(for: flag)
            if flags & flag == 0 { result &= ~sides; continue }
            if flags & sides == 0 {
                let preferred = current & sides
                result |= preferred == 0 ? (keys.first { $0.1 == flag }?.2 ?? 0) : preferred
            }
        }
        return result
    }

    public static func steps(from source: UInt64, to target: UInt64) -> [Step] {
        var current = normalized(source)
        let desired = normalized(target, preferring: current)
        var result: [Step] = []
        func change(_ key: (UInt16, UInt64, UInt64), down: Bool) {
            if down { current |= key.2 } else { current &= ~key.2 }
            if current & Modifiers.sideBits(for: key.1) == 0 { current &= ~key.1 }
            else { current |= key.1 }
            result.append(Step(code: key.0, flags: current))
        }
        for key in keys where current & key.2 != 0 && desired & key.2 == 0 { change(key, down: false) }
        // Fn has no left/right device bit. Unlike Caps Lock, it is a
        // momentary modifier, so transition its generic flag explicitly.
        if current & Modifiers.fn != 0 && desired & Modifiers.fn == 0 {
            current &= ~Modifiers.fn
            result.append(Step(code: 63, flags: current))
        }
        for key in keys where current & key.2 == 0 && desired & key.2 != 0 { change(key, down: true) }
        if current & Modifiers.fn == 0 && desired & Modifiers.fn != 0 {
            current |= Modifiers.fn
            result.append(Step(code: 63, flags: current))
        }
        return result
    }
}
