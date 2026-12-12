import Foundation

/// Runs potentially blocking system queries outside the input run loop.
/// One operation may be outstanding; a late result is discarded, not cached
/// or reused for a subsequent event. A stalled system call cannot create an
/// unbounded queue of work or make its caller wait indefinitely.
public final class BoundedFreshQuery<Value> {
    private final class Reply {
        let ready = DispatchSemaphore(value: 0)
        var value: Value?
    }

    private let queue: DispatchQueue
    private let lock = NSLock()
    private var busy = false
    private let maximumWait: TimeInterval

    public init(label: String, maximumWait: TimeInterval) {
        precondition(maximumWait.isFinite && maximumWait > 0 && maximumWait <= 1)
        self.maximumWait = maximumWait
        queue = DispatchQueue(label: label, qos: .userInitiated)
    }

    public func read(deadline requestedDeadline: TimeInterval,
                     operation: @escaping (TimeInterval) -> Value?) -> Value? {
        let now = ProcessInfo.processInfo.systemUptime
        guard requestedDeadline.isFinite, requestedDeadline > now else { return nil }
        let deadline = min(requestedDeadline, now + maximumWait)
        lock.lock()
        guard !busy else { lock.unlock(); return nil }
        busy = true
        lock.unlock()

        let reply = Reply()
        queue.async { [self] in
            let value = ProcessInfo.processInfo.systemUptime < deadline ? operation(deadline) : nil
            if ProcessInfo.processInfo.systemUptime < deadline { reply.value = value }
            lock.lock()
            busy = false
            lock.unlock()
            reply.ready.signal()
        }
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        guard remaining > 0,
              reply.ready.wait(timeout: .now() + remaining) == .success,
              ProcessInfo.processInfo.systemUptime < deadline else { return nil }
        // The semaphore establishes completion before reading the reply.
        return reply.value
    }
}
