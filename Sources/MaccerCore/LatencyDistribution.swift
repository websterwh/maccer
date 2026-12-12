/// Bounded aggregate timing with no per-event sample storage or input data.
/// Quantiles are upper bounds of fixed histogram buckets, not exact samples.
public struct LatencyDistribution {
    public static let bounds: [UInt64] = [1_000, 2_000, 4_000, 8_000, 16_000, 32_000, 64_000, 100_000, 250_000, 500_000, 1_000_000,
        2_000_000, 4_000_000, 8_000_000, 12_000_000, 16_000_000, 25_000_000,
        40_000_000, 55_000_000, 80_000_000, 100_000_000, 150_000_000,
        250_000_000, 500_000_000, 1_000_000_000]
    private var bins = [UInt64](repeating: 0, count: bounds.count + 1)
    public private(set) var count: UInt64 = 0
    public private(set) var total: UInt64 = 0
    public private(set) var peak: UInt64 = 0
    public private(set) var overBudget: UInt64 = 0
    public init() {}

    public mutating func record(_ nanos: UInt64) {
        count += 1
        total = total.addingReportingOverflow(nanos).overflow ? .max : total + nanos
        peak = max(peak, nanos)
        if nanos > 80_000_000 { overBudget += 1 }
        let index = Self.bounds.firstIndex(where: { nanos <= $0 }) ?? Self.bounds.count
        bins[index] += 1
    }

    public func percentileUpperBound(_ fraction: Double) -> UInt64? {
        guard count > 0, fraction.isFinite, fraction > 0, fraction <= 1 else { return nil }
        let rank = UInt64((Double(count) * fraction).rounded(.up))
        var cumulative: UInt64 = 0
        for (index, n) in bins.enumerated() {
            cumulative += n
            if cumulative >= rank { return index < Self.bounds.count ? min(peak, Self.bounds[index]) : peak }
        }
        return nil
    }
}
