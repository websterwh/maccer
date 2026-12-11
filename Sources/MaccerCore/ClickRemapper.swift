/// A click is one gesture: make the same decision for down, drag and up.
/// The platform adapter is responsible for translating native event flags.
public struct ClickRemapper {
    public enum Phase {
        case down, drag, up
    }

    private var remapping = false
    public var isRemapping: Bool { remapping }

    public init() {}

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
