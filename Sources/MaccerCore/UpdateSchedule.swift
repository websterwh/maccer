import Foundation

public struct UpdateSchedule {
    public private(set) var nextCheck: Date?
    private var postponedTag: String?
    private var postponedUntil: Date?

    public init() {}

    public mutating func configure(enabled: Bool, now: Date) {
        nextCheck = enabled ? now.addingTimeInterval(5) : nil
        if !enabled { postponedTag = nil; postponedUntil = nil }
    }

    public func isDue(at now: Date) -> Bool {
        nextCheck.map { $0 <= now } ?? false
    }

    public mutating func completed(success: Bool, now: Date) {
        guard nextCheck != nil else { return }
        nextCheck = now.addingTimeInterval(success ? 3600 : 900)
    }

    public mutating func retrySoon(now: Date) {
        guard nextCheck != nil else { return }
        nextCheck = now.addingTimeInterval(300)
    }

    public mutating func postpone(tag: String, now: Date) {
        postponedTag = tag
        postponedUntil = now.addingTimeInterval(6 * 3600)
    }

    public func canOffer(tag: String, now: Date) -> Bool {
        postponedTag != tag || postponedUntil.map { $0 <= now } != false
    }
}
