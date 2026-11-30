import Foundation

/// Bounded, explicitly started in-memory session.
public struct DiagnosticBuffer {
    public let capacity: Int
    public let duration: TimeInterval
    public private(set) var startedAt: TimeInterval?
    public private(set) var stoppedAt: TimeInterval?
    public private(set) var omitted = 0
    public private(set) var lines: [String] = []
    public init(capacity: Int = 1500, duration: TimeInterval = 120) {
        self.capacity = max(1, capacity)
        self.duration = max(1, duration)
    }
    public var hasSession: Bool { startedAt != nil }
    public func isActive(at now: TimeInterval) -> Bool {
        guard let start = startedAt, stoppedAt == nil else { return false }
        return now - start < duration
    }
    public mutating func start(at now: TimeInterval) {
        lines.removeAll(keepingCapacity: true)
        omitted = 0; startedAt = now; stoppedAt = nil
    }
    public mutating func stop(at now: TimeInterval) {
        guard let start = startedAt, stoppedAt == nil else { return }
        stoppedAt = min(now, start + duration)
    }
    public mutating func append(_ line: String, at now: TimeInterval) {
        guard isActive(at: now), let start = startedAt else { return }
        guard lines.count < capacity else { omitted += 1; return }
        lines.append(String(format: "%8.3f", max(0, now - start)) + "  " + String(line.prefix(600)).replacingOccurrences(of: "\n", with: " "))
    }
    public mutating func clear() {
        lines.removeAll(keepingCapacity: false)
        startedAt = nil; stoppedAt = nil; omitted = 0
    }
}
