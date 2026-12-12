import Foundation

/// Cancellation generation for a user-session action admitted by a
/// particular native configuration/foreground/session. No input history.
public final class ActionEpoch {
    private let lock = NSLock()
    private var generation: UInt64 = 0
    public init() {}
    public func capture() -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        return generation
    }
    public func invalidate() {
        lock.lock(); defer { lock.unlock() }
        generation &+= 1
    }
    public func isCurrent(_ token: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return token == generation
    }
}

/// Bounded serial launch admission. Reserve before acknowledging a broker
/// request; abandoning the reservation releases its slot. Slow or expired
/// work cannot create an unbounded backlog of user-session launch requests.
public final class ActionLaunchQueue {
    public final class Reservation {
        private let lock = NSLock()
        private var owner: ActionLaunchQueue?
        fileprivate init(_ owner: ActionLaunchQueue) { self.owner = owner }
        @discardableResult
        public func start(_ work: @escaping () -> Void) -> Bool {
            lock.lock()
            let queue = owner
            owner = nil
            lock.unlock()
            guard let queue else { return false }
            queue.worker.async {
                defer { queue.slots.signal() }
                work()
            }
            return true
        }
        deinit { owner?.slots.signal() }
    }

    private let worker: DispatchQueue
    private let slots: DispatchSemaphore
    public init(label: String, capacity: Int = 8) {
        precondition((1...32).contains(capacity))
        worker = DispatchQueue(label: label, qos: .userInitiated)
        slots = DispatchSemaphore(value: capacity)
    }
    public func reserve() -> Reservation? {
        guard slots.wait(timeout: .now()) == .success else { return nil }
        return Reservation(self)
    }
}
