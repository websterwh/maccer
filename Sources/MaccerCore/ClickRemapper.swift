/// A click is one gesture: make the same decision for down, drag and up.
/// The platform adapter is responsible for translating native event flags.
public struct ClickRemapper {
    public enum Phase {
        case down, drag, up
    }

    private var remapping = false
    public var isRemapping: Bool { remapping }

    public init() {}

    /// Mouse and trackpad events carry the session modifier state. Trust
    /// this event, never the last keyboard or a cached flagsChanged event.
    public static func pointerModifiers(_ raw: UInt64) -> UInt64 {
        var modifiers = raw & Modifiers.all
        for flag in [Modifiers.control, Modifiers.command, Modifiers.shift, Modifiers.option]
            where raw & Modifiers.sideBits(for: flag) != 0 {
            modifiers |= flag
        }
        return modifiers
    }

    public static func commandClick(_ input: Stroke) -> Stroke {
        var result = input
        result.modifiers = (input.modifiers & ~Modifiers.control) | Modifiers.command
        let remaining = (input.sides ?? 0) & ~Modifiers.sideBits(for: Modifiers.control)
        result.sides = remaining | ((input.sides ?? 0) & 0x2000 != 0 ? 16 : 8)
        return result
    }

    public mutating func shouldRemap(
        _ phase: Phase,
        control: Bool,
        command: Bool,
        option: Bool,
        enabled: Bool,
        inScope: Bool
    ) -> Bool {
        switch phase {
        case .down:
            remapping = enabled && inScope && control && !command && !option
            return remapping
        case .drag:
            return remapping
        case .up:
            let result = remapping
            remapping = false
            return result
        }
    }

    public mutating func reset() {
        remapping = false
    }
}

/// Matches the user's selected bundle identifiers, or every app in global mode.
public struct ApplicationScope {
    public let systemWide: Bool
    public let identifiers: Set<String>

    public init(systemWide: Bool, identifiers: Set<String>) {
        self.systemWide = systemWide
        self.identifiers = identifiers
    }

    public func contains(_ bundleIdentifier: String?) -> Bool {
        if systemWide { return true }
        guard let bundleIdentifier else { return false }
        return identifiers.contains(bundleIdentifier)
    }
}
