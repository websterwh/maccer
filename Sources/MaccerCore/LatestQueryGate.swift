/// Single-owner scheduling state for asynchronous, coalesced health probes.
/// A superseded completion cannot apply stale authorization to the new
/// application/session. No matter how many requests arrive while busy,
/// at most one subsequent operation is scheduled.
public struct LatestQueryGate {
    public enum Completion: Equatable {
        case accepted
        case superseded(next: UInt64)
        case ignored
    }
    private var generation: UInt64 = 0
    private var running: UInt64?
    public init() {}

    public mutating func request() -> UInt64? {
        generation &+= 1
        guard running == nil else { return nil }
        running = generation
        return generation
    }

    public mutating func complete(_ token: UInt64) -> Completion {
        guard running == token else { return .ignored }
        if token != generation {
            running = generation
            return .superseded(next: generation)
        }
        running = nil
        return .accepted
    }
}
