// Test-only reference model. Never linked into Maccer.
#if SWIFT_PACKAGE
@testable import MaccerCore
#endif
import Foundation

/// Only report forms represented by the pinned virtual HID descriptor.
/// Unknown/vendor-defined data is not interpreted as a keyboard usage.
public enum HIDReportRoute: Int32 {
    case unsupported = 0, keyboard, consumer, system, button, x, y, wheel, pan

    public static func classify(page: UInt32, usage: UInt32, relative: Bool,
                                minimum: Int64, maximum: Int64) -> Self {
        if relative {
            guard minimum >= -127, maximum <= 127, minimum < 0, maximum > 0 else { return .unsupported }
            switch (page, usage) {
            case (1, 0x30): return .x
            case (1, 0x31): return .y
            case (1, 0x38): return .wheel
            case (12, 0x238): return .pan
            default: return .unsupported
            }
        }
        guard minimum == 0, maximum == 1 else { return .unsupported }
        switch page {
        case 7 where (4...255).contains(usage): return .keyboard
        case 12 where (1...768).contains(usage): return .consumer
        case 1 where (0x81...0x83).contains(usage): return .system
        case 9 where (1...32).contains(usage): return .button
        default: return .unsupported
        }
    }
}

public struct HIDPointerReport: Equatable {
    public var buttons: UInt32 = 0
    public var x: Int8 = 0
    public var y: Int8 = 0
    public var wheel: Int8 = 0
    public var pan: Int8 = 0
}

public enum HIDAuxiliaryReport: Equatable {
    case consumer([UInt16])
    case system([UInt16])
    case pointer(HIDPointerReport)
}

/// Aggregate held auxiliary usages across devices, preserving button
/// ownership and never replaying a relative delta after the current event.
public struct HIDAuxiliaryEngine {
    private var consumers: [UInt64: Set<UInt16>] = [:]
    private var systems: [UInt64: Set<UInt16>] = [:]
    private var buttons: [UInt64: UInt32] = [:]
    public private(set) var failed = false
    public init() {}

    public var buttonMask: UInt32 { buttons.values.reduce(0, |) }

    /// Only a real state transition may interrupt another device's gesture.
    /// Validation of the usage/value is performed by the router first.
    func controlChanges(route: HIDReportRoute, device: UInt64, usage: UInt16, down: Bool) -> Bool {
        let state = route == .consumer ? consumers : systems
        return (state[device]?.contains(usage) == true) != down
    }

    /// Clear all local ownership even after a report-capacity failure.
    mutating func reset() {
        consumers.removeAll()
        systems.removeAll()
        buttons.removeAll()
        failed = false
    }

    private static func update(_ state: inout [UInt64: Set<UInt16>], device: UInt64,
                               usage: UInt16, down: Bool) -> [UInt16]? {
        let previous = Set(state.values.flatMap { $0 })
        var keys = state[device, default: []]
        if down { keys.insert(usage) } else { keys.remove(usage) }
        state[device] = keys.isEmpty ? nil : keys
        let next = Set(state.values.flatMap { $0 })
        return next == previous ? nil : next.sorted()
    }

    public mutating func process(route: HIDReportRoute, device: UInt64, usage: UInt16,
                                 value: Int64) -> [HIDAuxiliaryReport] {
        guard !failed else { return [] }
        switch route {
        case .consumer, .system:
            guard value == 0 || value == 1,
                  route == .consumer ? (1...768).contains(usage) : (0x81...0x83).contains(usage) else {
                failed = true; return []
            }
            let next = route == .consumer
                ? Self.update(&consumers, device: device, usage: usage, down: value == 1)
                : Self.update(&systems, device: device, usage: usage, down: value == 1)
            guard let next else { return [] }
            guard next.count <= 32 else { failed = true; return [] }
            return [route == .consumer ? .consumer(next) : .system(next)]
        case .button:
            guard (1...32).contains(usage), value == 0 || value == 1 else { failed = true; return [] }
            let old = buttonMask
            var bits = buttons[device, default: 0]
            let mask = UInt32(1) << (usage - 1)
            if value == 1 { bits |= mask } else { bits &= ~mask }
            buttons[device] = bits == 0 ? nil : bits
            return old == buttonMask ? [] : [.pointer(.init(buttons: buttonMask))]
        case .x, .y, .wheel, .pan:
            guard (-127...127).contains(value) else { failed = true; return [] }
            guard value != 0 else { return [] }
            var report = HIDPointerReport(buttons: buttonMask)
            let delta = Int8(value)
            switch route {
            case .x: report.x = delta
            case .y: report.y = delta
            case .wheel: report.wheel = delta
            case .pan: report.pan = delta
            default: break
            }
            return [.pointer(report)]
        default:
            failed = true; return []
        }
    }

    public mutating func removeDevice(_ device: UInt64) -> [HIDAuxiliaryReport] {
        let beforeConsumer = Set(consumers.values.flatMap { $0 })
        let beforeSystem = Set(systems.values.flatMap { $0 })
        let beforeButtons = buttonMask
        consumers.removeValue(forKey: device)
        systems.removeValue(forKey: device)
        buttons.removeValue(forKey: device)
        let afterConsumer = Set(consumers.values.flatMap { $0 })
        let afterSystem = Set(systems.values.flatMap { $0 })
        var result: [HIDAuxiliaryReport] = []
        if beforeConsumer != afterConsumer { result.append(.consumer(afterConsumer.sorted())) }
        if beforeSystem != afterSystem { result.append(.system(afterSystem.sorted())) }
        if beforeButtons != buttonMask { result.append(.pointer(.init(buttons: buttonMask))) }
        return result
    }
}
