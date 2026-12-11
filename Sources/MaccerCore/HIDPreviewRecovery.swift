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

    public mutating func shouldRestoreNative(leaseAvailable: Bool, now: TimeInterval) -> Bool {
        guard leaseAvailable else {
            observedHelper = true
            return false
        }
        return observedHelper || now >= deadline
    }
}
