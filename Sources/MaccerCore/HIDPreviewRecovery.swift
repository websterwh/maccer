import Foundation

/// The native backend remains stopped until a hardware session has finished,
/// or an unused authorization window expires. A busy/unknown lease always
/// wins over the deadline. The native tap must still acquire its own lease.
public struct HIDPreviewRecovery {
    public private(set) var observedHelper = false
    private let deadline: TimeInterval

    public init(now: TimeInterval, authorizationWindow: TimeInterval = 120) {
        deadline = now + max(0, authorizationWindow)
    }

    public mutating func shouldRestoreNative(leaseAvailable: Bool, now: TimeInterval,
                                             attempted: Bool = false, authorizationEnded: Bool = false) -> Bool {
        guard leaseAvailable else {
            observedHelper = true
            return false
        }
        // A fast failed helper may acquire and release the lease between
        // polling ticks. Its one-use claim is durable evidence of an attempt.
        // A revoked unused authorization also no longer needs the full wait.
        return observedHelper || attempted || authorizationEnded || now >= deadline
    }
}
