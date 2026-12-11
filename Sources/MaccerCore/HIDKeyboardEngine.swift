import Foundation

/// USB keyboard-page usages, independent of Quartz keyboard-event metadata.
/// This module has no device access, logging, or privileged side effects.
public enum HIDKeyboardUsage {
    private static let pairs: [(UInt16, UInt16)] = [
        (4,0),(5,11),(6,8),(7,2),(8,14),(9,3),(10,5),(11,4),(12,34),(13,38),(14,40),(15,37),(16,46),(17,45),(18,31),(19,35),(20,12),(21,15),(22,1),(23,17),(24,32),(25,9),(26,13),(27,7),(28,16),(29,6),
        (30,18),(31,19),(32,20),(33,21),(34,23),(35,22),(36,26),(37,28),(38,25),(39,29),
        (40,36),(41,53),(42,51),(43,48),(44,49),(45,27),(46,24),(47,33),(48,30),(49,42),(51,41),(52,39),(53,50),(54,43),(55,47),(56,44),(57,57),
        (58,122),(59,120),(60,99),(61,118),(62,96),(63,97),(64,98),(65,100),(66,101),(67,109),(68,103),(69,111),
        (70,105),(73,114),(74,115),(75,116),(76,117),(77,119),(78,121),(79,124),(80,123),(81,125),(82,126),
        (83,71),(84,75),(85,67),(86,78),(87,69),(88,76),(89,83),(90,84),(91,85),(92,86),(93,87),(94,88),(95,89),(96,91),(97,92),(98,82),(99,65),(103,81),
        (104,105),(105,107),(106,113),(107,106),(108,64),(109,79),(110,80),(111,90),
        (224,59),(225,56),(226,58),(227,55),(228,62),(229,60),(230,61),(231,54)
    ]
    private static let macCodes = Dictionary(uniqueKeysWithValues: pairs)
    private static let hidCodes = Dictionary(pairs.map { ($0.1,$0.0) }, uniquingKeysWith: { _, newer in newer })
    public static func macCode(_ usage: UInt16) -> UInt16? { macCodes[usage] }
    public static func usage(_ macCode: UInt16) -> UInt16? { hidCodes[macCode] }
    public static func modifierBit(_ usage: UInt16) -> UInt8? {
        guard (224...231).contains(usage) else { return nil }
        return 1 << (usage - 224)
    }
    private static let flagsByBit: [(UInt64, UInt64)] = [
        (Modifiers.control, 1), (Modifiers.shift, 2), (Modifiers.option, 32), (Modifiers.command, 8),
        (Modifiers.control, 0x2000), (Modifiers.shift, 4), (Modifiers.option, 64), (Modifiers.command, 16)
    ]
    public static func flags(_ bits: UInt8) -> UInt64 {
        flagsByBit.enumerated().reduce(0) { result, entry in
            bits & (1 << entry.offset) == 0 ? result : result | entry.element.0 | entry.element.1
        }
    }
    public static func bits(_ flags: UInt64, preferring current: UInt8 = 0) -> UInt8 {
        let normalized = ModifierTransition.normalized(flags, preferring: self.flags(current))
        return flagsByBit.enumerated().reduce(0) { result, entry in
            normalized & entry.element.0 != 0 && normalized & entry.element.1 != 0 ? result | (1 << entry.offset) : result
        }
    }
}

/// The state needed by the virtual keyboard report, not a history of keystrokes.
public struct HIDKeyboardReport: Equatable {
    public var modifiers: UInt8
    public var keys: [UInt16]
    public init(modifiers: UInt8 = 0, keys: [UInt16] = []) {
        self.modifiers = modifiers
        self.keys = Array(Set(keys)).sorted()
    }
}

public struct HIDApplicationContext {
    public let bundle: String
    public let path: String
    public let capsLock: Bool
    public init(bundle: String, path: String = "", capsLock: Bool = false) {
        self.bundle = bundle
        self.path = path
        self.capsLock = capsLock
    }
}

/// Experimental keyboard-page engine, with per-device held state.
/// Unsupported matching rules are passed through, not silently replaced by
/// a lower-priority rule. No shell actions or protected text leave this engine.
/// A platform adapter must provide a valid foreground context and release the
/// device if the virtual output is lost. This is not the live device adapter.
public struct HIDKeyboardEngine {
    private struct Held {
        let device: UInt64
        let input: UInt16
        let output: UInt16
        let consumed: UInt64
        let target: UInt64
        let mapped: Bool
    }
    private let rules: [UInt16: [CompiledRule]]
    private var deviceModifiers: [UInt64: UInt8] = [:]
    private var physicalModifiers: UInt8 { deviceModifiers.values.reduce(0, |) }
    private var held: [Held] = []
    private var report = HIDKeyboardReport()
    public var enabled = true
    public private(set) var capacityExceeded = false

    public init(rules: [RemapRule]) {
        // Keep original priority, including unsupported matching rules.
        self.rules = Dictionary(grouping: rules.filter { $0.enabled && $0.input.kind == "key" }.map(CompiledRule.init)) { $0.rule.input.code }
    }

    /// Reset on device removal, suspend or transport failure. Always emit
    /// the empty report before releasing ownership of a working device.
    @discardableResult
    public mutating func reset() -> HIDKeyboardReport {
        deviceModifiers.removeAll(keepingCapacity: true)
        capacityExceeded = false
        held.removeAll(keepingCapacity: true)
        report = HIDKeyboardReport()
        return report
    }

    private func passthrough(_ usage: UInt16, device: UInt64) -> Held {
        Held(device: device, input: usage, output: usage, consumed: 0, target: 0, mapped: false)
    }

    private func mapping(_ usage: UInt16, device: UInt64, context: HIDApplicationContext?) -> Held {
        guard enabled, let context, !context.bundle.isEmpty,
              !InputSafety.excludedApplication(context.bundle),
              let code = HIDKeyboardUsage.macCode(usage), !KeyCodes.isModifier(code),
              let candidates = rules[code] else { return passthrough(usage, device: device) }
        let flags = HIDKeyboardUsage.flags(physicalModifiers) | (context.capsLock ? Modifiers.caps : 0)
        let input = Stroke(code: code, modifiers: flags & Modifiers.all, sides: flags & Modifiers.sideMask)
        for compiled in candidates where compiled.rule.matches(input) {
            let rule = compiled.rule
            if context.path.isEmpty && rule.conditions.contains(where: { !$0.paths.isEmpty }) { return passthrough(usage, device: device) }
            // App scoping can be evaluated safely even if a rule has an
            // unsupported focus/variable condition. Such a rule may shadow
            // the following rules, so conservatively pass through.
            var appOnly = rule
            appOnly.conditions = rule.conditions.filter { $0.type == "frontmost_application_if" || $0.type == "frontmost_application_unless" }
            let matcher = appOnly.conditions.count == rule.conditions.count ? compiled : CompiledRule(appOnly)
            guard matcher.matches(input, bundle: context.bundle, path: context.path, variable: { _ in "0" }) else { continue }
            guard appOnly.conditions.count == rule.conditions.count,
                  rule.input.modifiers & (Modifiers.caps | Modifiers.fn) == 0,
                  rule.alone.isEmpty, rule.actions.count == 1,
                  let action = rule.actions.first, action.kind == "stroke", action.repeats,
                  action.lazy != true, let output = action.stroke, output.kind == "key",
                  !KeyCodes.isModifier(output.code),
                  output.modifiers & (Modifiers.fn | Modifiers.caps) == 0,
                  let targetUsage = output.code == code ? usage : HIDKeyboardUsage.usage(output.code)
            else { return passthrough(usage, device: device) }
            // Optional physical modifiers pass through, like the native engine.
            let target = output.modifiers | (output.sides ?? 0)
            return Held(device: device, input: usage, output: targetUsage, consumed: rule.input.modifiers, target: target, mapped: true)
        }
        return passthrough(usage, device: device)
    }

    private func modifiers(for key: Held?) -> UInt8 {
        guard let key, key.mapped else { return physicalModifiers }
        let current = HIDKeyboardUsage.flags(physicalModifiers)
        // If the physical required modifier has been released, release its
        // synthetic counterpart immediately rather than leaving it stuck.
        guard current & key.consumed == key.consumed else { return physicalModifiers }
        let remaining = current & ~(key.consumed | Modifiers.sideBits(for: key.consumed))
        return HIDKeyboardUsage.bits(remaining | key.target, preferring: physicalModifiers)
    }

    /// Device removal must not release keys or modifiers held by another
    /// keyboard. The current live preview still selects only one interface.
    public mutating func removeDevice(_ device: UInt64) -> [HIDKeyboardReport] {
        let previous = report
        deviceModifiers.removeValue(forKey: device)
        held.removeAll { $0.device == device }
        report = HIDKeyboardReport(modifiers: modifiers(for: held.last), keys: held.map(\.output))
        if report == previous { return [] }
        if report.modifiers != previous.modifiers && report.keys != previous.keys {
            return [HIDKeyboardReport(modifiers: previous.modifiers, keys: report.keys), report]
        }
        return [report]
    }

    /// Input is a USB keyboard-page usage and its physical up/down state.
    /// A duplicate down does not synthesize a second press: the virtual HID
    /// device/OS handles autorepeat. App changes cannot change a held key's
    /// selected output. The last pressed nonmodifier determines report modifiers
    /// when overlapping chords have incompatible requirements.
    public mutating func process(usage: UInt16, down: Bool, context: HIDApplicationContext?, device: UInt64 = 0) -> [HIDKeyboardReport] {
        guard usage >= 4 else { return [] } // USB HID rollover/error codes
        let previous = report
        if let bit = HIDKeyboardUsage.modifierBit(usage) {
            var bits = deviceModifiers[device, default: 0]
            if down { bits |= bit } else { bits &= ~bit }
            if bits == 0 { deviceModifiers.removeValue(forKey: device) }
            else { deviceModifiers[device] = bits }
        } else if down {
            guard !held.contains(where: { $0.device == device && $0.input == usage }) else { return [] }
            // Driver reports contain 32 nonmodifier usages. Never silently
            // truncate a report or accept more state than the output supports.
            guard held.count < 32 else { capacityExceeded = true; return [] }
            held.append(mapping(usage, device: device, context: context))
        } else {
            guard let index = held.firstIndex(where: { $0.device == device && $0.input == usage }) else { return [] }
            held.remove(at: index)
        }
        report = HIDKeyboardReport(modifiers: modifiers(for: held.last), keys: held.map(\.output))
        guard report != previous else { return [] }
        // For a key transition, emit modifier changes separately so the
        // target application sees the intended flags before a press and
        // sees the mapped key released before the physical flags return.
        if report.modifiers != previous.modifiers && report.keys != previous.keys {
            let intermediate = down
                ? HIDKeyboardReport(modifiers: report.modifiers, keys: previous.keys)
                : HIDKeyboardReport(modifiers: previous.modifiers, keys: report.keys)
            return [intermediate, report]
        }
        return [report]
    }
}
