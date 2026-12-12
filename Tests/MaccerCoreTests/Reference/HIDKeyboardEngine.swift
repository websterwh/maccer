// Test-only reference model. Never linked into Maccer.
#if SWIFT_PACKAGE
@testable import MaccerCore
#endif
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
    /// Apple top-case Fn output is a separate driver report, not a ninth
    /// standard USB modifier bit. It does not authorize vendor input capture.
    public var fn: Bool
    public init(modifiers: UInt8 = 0, keys: [UInt16] = [], fn: Bool = false) {
        self.modifiers = modifiers
        self.keys = Array(Set(keys)).sorted()
        self.fn = fn
    }
}

public struct HIDApplicationContext {
    public let bundle: String
    public let path: String
    public let capsLock: Bool
    public let processID: Int32?
    public init(bundle: String, path: String = "", capsLock: Bool = false, processID: Int32? = nil) {
        self.bundle = bundle
        self.path = path
        self.capsLock = capsLock
        self.processID = processID
    }
}

/// Keyboard-page rule engine with per-device ownership. Hardware output is
/// limited to keyboard reports. Actions requiring the GUI user's privileges
/// or an authoritative accessibility focus snapshot are never run as root.
public struct HIDKeyboardEngine {
    private struct Held {
        let device: UInt64
        let input: UInt16
        var output: UInt16?
        let consumed: UInt64
        let target: UInt64
        let mapped: Bool
    }
    private struct Candidate {
        let full: CompiledRule
        let supportedConditions: Bool
        let focusConditions: Bool
        let deferredShape: Bool
        init(_ rule: RemapRule) {
            full = CompiledRule(rule)
            supportedConditions = rule.conditions.allSatisfy { Self.isAppCondition($0) ||
                (($0.type == "variable_if" || $0.type == "variable_unless") && Self.localVariable($0.name)) }
            focusConditions = rule.conditions.contains(where: HIDUserActionPolicy.isFocusCondition) &&
                rule.conditions.allSatisfy { Self.isAppCondition($0) || HIDUserActionPolicy.isFocusCondition($0) || HIDUserActionPolicy.isLocalVariable($0) }
            deferredShape = HIDKeyboardEngine.deferredModifierShape(rule)
        }
        private static func isAppCondition(_ condition: Condition) -> Bool {
            condition.type == "frontmost_application_if" || condition.type == "frontmost_application_unless"
        }
        static func localVariable(_ name: String) -> Bool {
            !name.isEmpty && !name.hasPrefix("accessibility.") && !name.hasPrefix("system.")
        }
    }
    private enum Plan {
        case hold(Held)
        case sequence([Action], consumed: UInt64)
        case userAction(HIDUserActionRequest)
    }
    private struct DeferredModifier {
        let device: UInt64
        let usage: UInt16
        let bit: UInt8
        let rule: RemapRule
        let context: HIDApplicationContext
        let started: TimeInterval
        var cancelled = false
    }
    private var deferred: DeferredModifier?
    private var lastContext: HIDApplicationContext?
    private let rules: [UInt16: [Candidate]]
    private let userActionIDs: Set<UUID>
    private let finderDeletionIDs: Set<UUID>
    private let focusResolver: ((HIDUserActionRequest) -> String?)?
    private var userActions: [HIDUserActionRequest] = []
    private var deviceModifiers: [UInt64: UInt8] = [:]
    private var physicalModifiers: UInt8 { deviceModifiers.values.reduce(0, |) }
    private var variables: [String: String] = [:]
    private var held: [Held] = []
    private var report = HIDKeyboardReport()
    public var enabled = true
    public var currentReport: HIDKeyboardReport { report }
    public var hasContextSensitiveState: Bool { deferred != nil || held.contains { $0.mapped && $0.output != nil } }
    public var physicalModifierBits: UInt8 { physicalModifiers }
    public private(set) var capacityExceeded = false

    /// IOHID can deliver duplicate values and orphan releases. They are not
    /// new keyboard input and must not interrupt an independent pointer hold.
    func isMeaningfulInput(usage: UInt16, down: Bool, device: UInt64) -> Bool {
        if let pending = deferred, pending.device == device, pending.usage == usage {
            return !down
        }
        if let bit = HIDKeyboardUsage.modifierBit(usage) {
            return (deviceModifiers[device, default: 0] & bit != 0) != down
        }
        return held.contains { $0.device == device && $0.input == usage } != down
    }

    public init(rules: [RemapRule], allowUserActions: Bool = false, allowFinderDeletion: Bool = false,
                focusResolver: ((HIDUserActionRequest) -> String?)? = nil) {
        // Preserve original priority even when a higher rule is unsupported.
        self.rules = Dictionary(grouping: rules.filter { $0.enabled && $0.input.kind == "key" }.map(Candidate.init)) { $0.full.rule.input.code }
        userActionIDs = allowUserActions ? Set(Dictionary(grouping: rules, by: \.id).compactMap { id, group in
            group.count == 1 && HIDUserActionPolicy.supports(group[0]) ? id : nil
        }) : []
        finderDeletionIDs = allowUserActions && allowFinderDeletion && focusResolver != nil
            ? Set(Dictionary(grouping: rules, by: \.id).compactMap { id, group in
                group.count == 1 && FinderDeletionPolicy.supports(group[0]) ? id : nil
            }) : []
        self.focusResolver = focusResolver
    }

    public mutating func takeUserActions() -> [HIDUserActionRequest] {
        defer { userActions.removeAll(keepingCapacity: true) }
        return userActions
    }

    /// Classify hardware support without inspecting input or executing actions.
    /// This is a structural check, not proof that a physical driver works.
    public static func supports(_ rule: RemapRule, allowUserActions: Bool = false, allowFocus: Bool = false) -> Bool {
        if allowUserActions && HIDUserActionPolicy.supports(rule) { return true }
        if KeyCodes.isModifier(rule.input.code) { return deferredModifierShape(rule) && Candidate(rule).supportedConditions }
        guard rule.input.kind == "key", !KeyCodes.isModifier(rule.input.code),
              HIDKeyboardUsage.usage(rule.input.code) != nil,
              rule.input.modifiers & (Modifiers.fn | Modifiers.caps) == 0,
              rule.alone.isEmpty, !rule.actions.isEmpty else { return false }
        let candidate = Candidate(rule)
        guard candidate.supportedConditions || (allowFocus && candidate.focusConditions) else { return false }
        return rule.actions.allSatisfy(supportsAction)
    }

    /// A lazy identity modifier is representable without inventing a new
    /// modifier mapping. More general modifier transforms remain unsupported.
    private static func deferredModifierShape(_ rule: RemapRule) -> Bool {
        guard rule.input.kind == "key", let usage = HIDKeyboardUsage.usage(rule.input.code),
              HIDKeyboardUsage.modifierBit(usage) != nil,
              rule.input.modifiers == 0, (rule.input.sides ?? 0) == 0, rule.optional == 0,
              rule.actions.count == 1, let action = rule.actions.first,
              action.kind == "stroke", action.lazy == true, action.repeats,
              let stroke = action.stroke, stroke.kind == "key", stroke.code == rule.input.code,
              stroke.modifiers == 0, (stroke.sides ?? 0) == 0,
              !rule.alone.isEmpty, rule.alone.count <= 32,
              rule.aloneTimeout.isFinite, rule.aloneTimeout > 0 else { return false }
        return rule.alone.allSatisfy { $0.kind == "stroke" && !$0.repeats && supportsAction($0) }
    }

    private func deferredRule(usage: UInt16, context: HIDApplicationContext?) -> RemapRule? {
        guard enabled, let context, !InputSafety.excludedApplication(context.bundle),
              physicalModifiers == 0, held.isEmpty, report.keys.isEmpty,
              let code = HIDKeyboardUsage.macCode(usage), let candidates = rules[code] else { return nil }
        let input = Stroke(code: code, modifiers: context.capsLock ? Modifiers.caps : 0)
        for candidate in candidates where candidate.full.rule.matches(input) {
            let rule = candidate.full.rule
            guard candidate.full.validPatterns else { return nil }
            if context.path.isEmpty && rule.conditions.contains(where: { !$0.paths.isEmpty }) { return nil }
            guard candidate.full.applicationMatches(bundle: context.bundle, path: context.path) else { continue }
            guard candidate.supportedConditions else { return nil }
            guard candidate.full.remainingConditionsMatch(variable: { variables[$0] ?? "0" }) else { continue }
            return candidate.deferredShape ? rule : nil
        }
        return nil
    }

    private func sameContext(_ a: HIDApplicationContext, _ b: HIDApplicationContext?) -> Bool {
        a.bundle == b?.bundle && a.path == b?.path && a.capsLock == b?.capsLock && a.processID == b?.processID
    }

    /// Cancel a tap on time/context changes without generating an unrelated
    /// shortcut. A lazy hold is replayed only when needed for physical input.
    public mutating func advance(context: HIDApplicationContext?, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> [HIDKeyboardReport] {
        var result: [HIDKeyboardReport] = []
        if !enabled || (lastContext.map {
            $0.bundle != context?.bundle || $0.path != context?.path ||
                $0.processID != context?.processID || $0.capsLock != context?.capsLock
        } ?? false) {
            // An old synthetic hold must not autorepeat into a new process.
            // Keep the underlying physical owner until its actual release.
            result += endMappedHolds()
        }
        lastContext = context
        guard let pending = deferred else { return result }
        if !sameContext(pending.context, context) || !enabled {
            result += interruptDeferredModifier()
            return result
        }
        if !now.isFinite || now < pending.started || now - pending.started > pending.rule.aloneTimeout {
            deferred?.cancelled = true
        }
        return result
    }

    public mutating func interruptDeferredModifier() -> [HIDKeyboardReport] {
        guard let pending = deferred else { return [] }
        deferred = nil
        deviceModifiers[pending.device, default: 0] |= pending.bit
        var result: [HIDKeyboardReport] = []
        endConflictingMappedHolds(target: modifierState(report))
        transition(to: desiredReport(), into: &result)
        return result
    }

    private static func supportsAction(_ action: Action) -> Bool {
        if action.kind == "variable" { return Candidate.localVariable(action.name) }
        guard action.kind == "stroke", action.lazy != true,
              let s = action.stroke, s.kind == "key", !KeyCodes.isModifier(s.code),
              HIDKeyboardUsage.usage(s.code) != nil, s.modifiers & Modifiers.caps == 0 else { return false }
        return true
    }

    @discardableResult
    public mutating func reset() -> HIDKeyboardReport {
        deferred = nil
        lastContext = nil
        userActions.removeAll(keepingCapacity: true)
        deviceModifiers.removeAll(keepingCapacity: true)
        variables.removeAll(keepingCapacity: true)
        capacityExceeded = false
        held.removeAll(keepingCapacity: true)
        report = HIDKeyboardReport()
        return report
    }

    private func passthrough(_ usage: UInt16, device: UInt64) -> Plan {
        .hold(Held(device: device, input: usage, output: usage, consumed: 0, target: 0, mapped: false))
    }

    private func mapping(_ usage: UInt16, device: UInt64, context: HIDApplicationContext?, now: TimeInterval) -> Plan {
        guard enabled, let context, !InputSafety.excludedApplication(context.bundle),
              let code = HIDKeyboardUsage.macCode(usage), !KeyCodes.isModifier(code),
              let candidates = rules[code] else { return passthrough(usage, device: device) }
        let flags = HIDKeyboardUsage.flags(physicalModifiers) | (context.capsLock ? Modifiers.caps : 0)
        let input = Stroke(code: code, modifiers: flags & Modifiers.all, sides: flags & Modifiers.sideMask)
        var focusRole: String?
        for candidate in candidates where candidate.full.rule.matches(input) {
            let rule = candidate.full.rule
            guard candidate.full.validPatterns else { return passthrough(usage, device: device) }
            if context.path.isEmpty && rule.conditions.contains(where: { !$0.paths.isEmpty }) {
                return passthrough(usage, device: device)
            }
            guard candidate.full.applicationMatches(bundle: context.bundle, path: context.path) else { continue }
            // Local variables are owned by this engine; a known false local
            // predicate can eliminate a rule before any GUI focus IPC.
            if rule.conditions.contains(where: { condition in
                HIDUserActionPolicy.isLocalVariable(condition) &&
                    ((variables[condition.name] ?? "0") == condition.value) != (condition.type == "variable_if")
            }) { continue }
            // An unsupported focus/system condition may shadow later rules.
            // Never guess it true or run a root-side shell/application action.
            if !candidate.supportedConditions {
                guard candidate.focusConditions, let focusResolver else { return passthrough(usage, device: device) }
                if focusRole == nil {
                    focusRole = focusResolver(HIDUserActionRequest(ruleID: rule.id, context: context, issuedAt: now, input: input, deviceID: device, purpose: .focus))
                }
                // A query failure is not evidence of non-text focus. It may
                // shadow lower-priority rules and must pass physical input.
                guard let role = focusRole, HIDUserActionPolicy.validFocusRole(role) else { return passthrough(usage, device: device) }
            }
            guard candidate.full.remainingConditionsMatch(variable: { $0 == HIDUserActionPolicy.focusVariable ? (focusRole ?? "0") : (variables[$0] ?? "0") }) else { continue }
            if userActionIDs.contains(rule.id) { return .userAction(HIDUserActionRequest(ruleID: rule.id, context: context, issuedAt: now, input: input, deviceID: device)) }
            if finderDeletionIDs.contains(rule.id) { return .userAction(HIDUserActionRequest(ruleID: rule.id, context: context, issuedAt: now, input: input, deviceID: device, purpose: .finderDeletion)) }
            guard rule.input.modifiers & (Modifiers.fn | Modifiers.caps) == 0,
                  rule.alone.isEmpty, !rule.actions.isEmpty,
                  rule.actions.allSatisfy(Self.supportsAction) else { return passthrough(usage, device: device) }
            if rule.actions.count == 1, let action = rule.actions.first,
               action.kind == "stroke", action.repeats, let output = action.stroke,
               let targetUsage = output.code == code ? usage : HIDKeyboardUsage.usage(output.code) {
                let target = output.modifiers | (output.sides ?? 0)
                return .hold(Held(device: device, input: usage, output: targetUsage, consumed: rule.input.modifiers, target: target, mapped: true))
            }
            return .sequence(rule.actions, consumed: rule.input.modifiers)
        }
        return passthrough(usage, device: device)
    }

    private struct ModifierState: Equatable {
        var bits: UInt8
        var fn = false
    }

    private func modifierState(_ report: HIDKeyboardReport) -> ModifierState {
        ModifierState(bits: report.modifiers, fn: report.fn)
    }

    private func modifiers(for key: Held?) -> ModifierState {
        guard let key, key.mapped else { return ModifierState(bits: physicalModifiers) }
        let current = HIDKeyboardUsage.flags(physicalModifiers)
        guard current & key.consumed == key.consumed else { return ModifierState(bits: physicalModifiers) }
        return ModifierState(bits: modifierBits(consuming: key.consumed, adding: key.target), fn: key.target & Modifiers.fn != 0)
    }

    private func modifierBits(consuming: UInt64, adding: UInt64) -> UInt8 {
        let current = HIDKeyboardUsage.flags(physicalModifiers)
        let remaining = current & ~(consuming | Modifiers.sideBits(for: consuming))
        return HIDKeyboardUsage.bits(remaining | adding, preferring: physicalModifiers)
    }

    private func desiredReport() -> HIDKeyboardReport {
        // A swallowed, completed one-shot does not own the global modifiers.
        let state = modifiers(for: held.last(where: { $0.output != nil }))
        return HIDKeyboardReport(modifiers: state.bits, keys: held.compactMap(\.output), fn: state.fn)
    }

    /// One keyboard report has exactly one modifier bitset. End an old
    /// synthetic hold before changing that bitset incompatibly. Keep the
    /// physical ownership entry until its real release, so duplicate downs
    /// cannot restart the old shortcut.
    private mutating func endConflictingMappedHolds(target: ModifierState) {
        let flags = HIDKeyboardUsage.flags(physicalModifiers)
        for i in held.indices where held[i].mapped && held[i].output != nil {
            if flags & held[i].consumed != held[i].consumed || modifiers(for: held[i]) != target {
                held[i].output = nil
            }
        }
    }

    private mutating func appendHold(_ requested: Held, into result: inout [HIDKeyboardReport]) {
        var key = requested
        let target = modifiers(for: key)
        if key.mapped && target != modifierState(report) &&
            held.contains(where: { !$0.mapped && $0.output != nil }) {
            // A remap must not change the modifiers of another physical key
            // that is still held. Pass the new key through instead.
            key = Held(device: key.device, input: key.input, output: key.input,
                       consumed: 0, target: 0, mapped: false)
        }
        endConflictingMappedHolds(target: modifiers(for: key))
        // Release an ended output BEFORE adding a new physical owner, even
        // when both use the same HID usage with different modifiers.
        transition(to: desiredReport(), into: &result)
        held.append(key)
    }

    /// Emit transitions in order: release keys before restoring modifiers,
    /// and establish modifiers before a new key-down. No event history.
    private mutating func transition(to next: HIDKeyboardReport, into result: inout [HIDKeyboardReport]) {
        guard report != next else { return }
        let retained = report.keys.filter { next.keys.contains($0) }
        if retained != report.keys && modifierState(report) != modifierState(next) {
            let released = HIDKeyboardReport(modifiers: report.modifiers, keys: retained, fn: report.fn)
            result.append(released)
            report = released
        }
        if modifierState(report) != modifierState(next) && report.keys != next.keys {
            let flags = HIDKeyboardReport(modifiers: next.modifiers, keys: report.keys, fn: next.fn)
            result.append(flags)
            report = flags
        }
        if report != next { result.append(next); report = next }
    }

    /// Preflight an entire one-shot sequence before mutating variables or
    /// emitting any reports. A collision with an already held output cannot
    /// be represented as an independent press in a single HID report.
    private func canExecute(_ actions: [Action], consuming: UInt64, inputUsage: UInt16) -> Bool {
        guard actions.count <= 32 else { return false }
        for action in actions where action.kind == "stroke" {
            guard let s = action.stroke,
                  let usage = HIDKeyboardUsage.macCode(inputUsage) == s.code ? inputUsage : HIDKeyboardUsage.usage(s.code),
                  !report.keys.contains(usage), report.keys.count < 32 else { return false }
        }
        // A distinct key with the same global flags is representable even
        // while another device holds a key. Only reject sequences that
        // would change shared modifiers/Fn or collide with an output.
        return report.keys.isEmpty || actions.allSatisfy { action in
            if action.kind == "variable" { return true }
            guard let stroke = action.stroke else { return false }
            return modifierBits(consuming: consuming, adding: stroke.modifiers | (stroke.sides ?? 0)) == report.modifiers &&
                (stroke.modifiers & Modifiers.fn != 0) == report.fn
        }
    }

    private mutating func execute(_ actions: [Action], consuming: UInt64,
                                  inputUsage: UInt16, into result: inout [HIDKeyboardReport]) {
        let baseline = report
        for action in actions {
            if action.kind == "variable" {
                variables[action.name] = action.value
            } else if let s = action.stroke,
                      let usage = HIDKeyboardUsage.macCode(inputUsage) == s.code ? inputUsage : HIDKeyboardUsage.usage(s.code) {
                let bits = modifierBits(consuming: consuming, adding: s.modifiers | (s.sides ?? 0))
                let fn = s.modifiers & Modifiers.fn != 0
                transition(to: HIDKeyboardReport(modifiers: bits, keys: baseline.keys + [usage], fn: fn), into: &result)
                transition(to: HIDKeyboardReport(modifiers: bits, keys: baseline.keys, fn: fn), into: &result)
            }
        }
        transition(to: baseline, into: &result)
    }

    /// Restore physical modifier state before an independent pointer gesture.
    /// Retain physical ownership of cancelled keys until their real releases.
    public mutating func endMappedHolds() -> [HIDKeyboardReport] {
        for i in held.indices where held[i].mapped { held[i].output = nil }
        var result: [HIDKeyboardReport] = []
        transition(to: desiredReport(), into: &result)
        return result
    }

    /// A real pointer press/scroll must see physical modifiers, but a mapped
    /// key whose virtual flags already agree can continue to be held.
    mutating func prepareForPointerInput() -> [HIDKeyboardReport] {
        endConflictingMappedHolds(target: ModifierState(bits: physicalModifiers))
        var result: [HIDKeyboardReport] = []
        transition(to: desiredReport(), into: &result)
        return result
    }

    private func preservesPointerModifiers(_ actions: [Action], consuming: UInt64) -> Bool {
        actions.allSatisfy { action in
            if action.kind == "variable" { return true }
            guard let stroke = action.stroke, stroke.modifiers & Modifiers.fn == 0 else { return false }
            return modifierBits(consuming: consuming, adding: stroke.modifiers | (stroke.sides ?? 0)) == physicalModifiers
        }
    }

    public mutating func removeDevice(_ device: UInt64) -> [HIDKeyboardReport] {
        // A disconnect is never a tap, including when another keyboard goes
        // away while a modifier is pending.
        var result: [HIDKeyboardReport] = []
        if deferred?.device == device { deferred = nil }
        else { result += interruptDeferredModifier() }
        deviceModifiers.removeValue(forKey: device)
        held.removeAll { $0.device == device }
        // A disconnected keyboard may have started a stateful action.
        // Do not carry its variables into a later, unrelated gesture.
        variables.removeAll(keepingCapacity: true)
        endConflictingMappedHolds(target: modifierState(report))
        transition(to: desiredReport(), into: &result)
        return result
    }

    /// Input is a keyboard-page usage and physical up/down state. Identical
    /// usages from different devices have separate ownership. Ordinary held
    /// chords still rely on the OS for autorepeat; one-shot sequences do not.
    public mutating func process(usage: UInt16, down: Bool, context: HIDApplicationContext?, device: UInt64 = 0,
                                 now: TimeInterval = ProcessInfo.processInfo.systemUptime,
                                 pointerButtonsDown: Bool = false) -> [HIDKeyboardReport] {
        guard usage >= 4 else { return [] }
        var result = advance(context: context, now: now)
        if let pending = deferred {
            if pending.device == device && pending.usage == usage {
                if down { return result } // duplicate report, not a new tap
                if !pending.cancelled && enabled && canExecute(pending.rule.alone, consuming: 0, inputUsage: usage) {
                    deferred = nil
                    execute(pending.rule.alone, consuming: 0, inputUsage: usage, into: &result)
                    return result
                }
            }
            result += interruptDeferredModifier()
        }
        if let bit = HIDKeyboardUsage.modifierBit(usage) {
            var bits = deviceModifiers[device, default: 0]
            guard (bits & bit != 0) != down else { return result }
            if down, !pointerButtonsDown, now.isFinite, let context, let rule = deferredRule(usage: usage, context: context) {
                deferred = DeferredModifier(device: device, usage: usage, bit: bit, rule: rule, context: context, started: now)
                return result
            }
            if down { bits |= bit } else { bits &= ~bit }
            if bits == 0 { deviceModifiers.removeValue(forKey: device) }
            else { deviceModifiers[device] = bits }
            endConflictingMappedHolds(target: modifierState(report))
        } else if down {
            guard !held.contains(where: { $0.device == device && $0.input == usage }) else { return result }
            guard held.count < 32 else { capacityExceeded = true; return [] }
            switch mapping(usage, device: device, context: context, now: now) {
            case .hold(let key):
                // Unlike Quartz, the virtual HID reports share a modifier
                // state. A same-flags mapping can coexist with a held mouse
                // button; a translated chord cannot change that button's flags.
                let requested = pointerButtonsDown && modifiers(for: key) != ModifierState(bits: physicalModifiers)
                    ? Held(device: device, input: usage, output: usage, consumed: 0, target: 0, mapped: false)
                    : key
                appendHold(requested, into: &result)
            case .sequence(let actions, let consumed):
                if canExecute(actions, consuming: consumed, inputUsage: usage),
                   !pointerButtonsDown || preservesPointerModifiers(actions, consuming: consumed) {
                    execute(actions, consuming: consumed, inputUsage: usage, into: &result)
                    held.append(Held(device: device, input: usage, output: nil, consumed: 0, target: 0, mapped: false))
                } else {
                    appendHold(Held(device: device, input: usage, output: usage, consumed: 0, target: 0, mapped: false), into: &result)
                }
            case .userAction(let request):
                // Never change application or launch a command in the middle
                // of a held physical/synthetic key. Keep the ordinary input.
                if !pointerButtonsDown, report.keys.isEmpty, now.isFinite, userActions.isEmpty {
                    userActions.append(request)
                    held.append(Held(device: device, input: usage, output: nil, consumed: 0, target: 0, mapped: false))
                } else {
                    appendHold(Held(device: device, input: usage, output: usage, consumed: 0, target: 0, mapped: false), into: &result)
                }
            }
        } else {
            guard let index = held.firstIndex(where: { $0.device == device && $0.input == usage }) else { return result }
            held.remove(at: index)
        }
        transition(to: desiredReport(), into: &result)
        return result
    }
}
