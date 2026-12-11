/// Never activate a suppressing event tap before input and output
/// authorization are both available. Pausing must release the tap entirely.
public struct RemappingReadiness {
    public let accessibility: Bool
    public let listening: Bool
    public let posting: Bool

    public init(accessibility: Bool, listening: Bool, posting: Bool) {
        self.accessibility = accessibility
        self.listening = listening
        self.posting = posting
    }

    public var authorized: Bool { accessibility && listening && posting }

    public func mayRun(enabled: Bool, external: Bool, interrupted: Bool) -> Bool {
        authorized && enabled && !external && !interrupted
    }
}
