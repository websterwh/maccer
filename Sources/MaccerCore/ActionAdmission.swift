import Foundation

/// One pending operation, with cancellation that never permits a replacement
/// to overlap the old operation's rollback/cleanup. No filesystem or GUI IO.
public final class ActionAdmission {
    private let lock = NSLock()
    private var current: UUID?
    private var owner: UUID?
    private var cancelled = false
    public init() {}
    public func begin(owner: UUID) -> UUID? {
        lock.lock(); defer { lock.unlock() }
        guard current == nil else { return nil }
        let id = UUID()
        current = id
        self.owner = owner
        cancelled = false
        return id
    }
    public func cancel(owner: UUID) {
        lock.lock(); defer { lock.unlock() }
        if current != nil && self.owner == owner { cancelled = true }
    }
    public func isCurrent(_ id: UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return current == id && !cancelled
    }
    public func finish(_ id: UUID) {
        lock.lock(); defer { lock.unlock() }
        if current == id { current = nil; owner = nil; cancelled = false }
    }
}
