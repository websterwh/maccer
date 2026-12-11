import AppKit
import ApplicationServices
import Carbon
import CoreGraphics
import MaccerCore

/// All input state is owned by the main run loop. Synthetic events carry a
/// private marker so the remapper never applies its own rules recursively.
final class EventTap {
    var enabled = true {
        didSet {
            guard oldValue != enabled else { return }
            if !enabled {
                stop()
                variables.removeAll()
            }
        }
    }
    private(set) var interrupted = false
    private var suspending = false
    var onInterrupted: (() -> Void)?
    var menuTracking = false

    func clearInterruption() { interrupted = false }
    var scope = ApplicationScope(systemWide: false, identifiers: [])
    var rules: [RemapRule] = [] {
        didSet {
            index = Dictionary(grouping: rules.filter(\.enabled).map(CompiledRule.init)) {
                Stroke(kind: $0.rule.input.kind, code: $0.rule.input.code)
            }
        }
    }
    private var index: [Stroke: [CompiledRule]] = [:]
    private var variables: [String: String] = [:]
    private var port: CFMachPort?
    private let backendLock = HIDBackendLock()
    private var source: CFRunLoopSource?
    private var remapper = ClickRemapper()
    private var physicalFnDown = false
    private var held: [Stroke: Held] = [:]
    private var taps: [UInt16: (rule: RemapRule, start: TimeInterval, pending: CGEvent?)] = [:]
    private let marker = Int64(0x4D4143434552)
    private let syntheticSource = CGEventSource(stateID: .privateState)
    private struct Held {
        let output: Stroke?
        let repeats: Bool
    }

    var isRunning: Bool {
        guard let port else { return false }
        return CGEvent.tapIsEnabled(tap: port)
    }

    @discardableResult
    func start() -> Bool {
        if isRunning { return true }
        let readiness = RemappingReadiness(accessibility: AXIsProcessTrusted(),
                                            listening: CGPreflightListenEventAccess(),
                                            posting: CGPreflightPostEventAccess())
        guard !suspending, readiness.mayRun(enabled: enabled, external: false, interrupted: interrupted),
              canActivate else { return false }
        stop()
        guard backendLock.acquire() else { return false }
        var started = false
        defer { if !started { backendLock.release() } }
        let events: [CGEventType] = [.keyDown, .keyUp, .flagsChanged,
            .leftMouseDown, .leftMouseUp, .leftMouseDragged,
            .rightMouseDown, .rightMouseUp, .rightMouseDragged,
            .otherMouseDown, .otherMouseUp, .otherMouseDragged, .scrollWheel]
        let mask = events.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        let callback: CGEventTapCallBack = { proxy, type, event, context in
            guard let context else { return Unmanaged.passUnretained(event) }
            let tap = Unmanaged<EventTap>.fromOpaque(context).takeUnretainedValue()
            guard let result = tap.process(type, event, proxy: proxy) else { return nil }
            return result === event ? Unmanaged.passUnretained(event) : Unmanaged.passRetained(result)
        }
        guard let newPort = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap,
            options: .defaultTap, eventsOfInterest: mask,
            callback: callback, userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return false }
        guard let newSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, newPort, 0) else {
            CFMachPortInvalidate(newPort)
            return false
        }
        port = newPort
        source = newSource
        CFRunLoopAddSource(CFRunLoopGetMain(), newSource, .commonModes)
        CGEvent.tapEnable(tap: newPort, enable: true)
        guard let actual = installedMask(), actual & mask == mask else {
            stop()
            return false
        }
        started = isRunning
        return started
    }

    var canActivate: Bool {
        let flags = CGEventSource.flagsState(.hidSystemState).rawValue
        let buttons = (0...4).contains { index in
            guard let button = CGMouseButton(rawValue: UInt32(index)) else { return false }
            return CGEventSource.buttonState(.hidSystemState, button: button)
        }
        let keys = (0...127).contains { code in
            code != 57 && CGEventSource.keyState(.hidSystemState, key: CGKeyCode(code))
        }
        return InputSafety.mayActivate(bundle: NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
                                       modifiers: flags, buttonDown: buttons, keyDown: keys,
                                       secureInput: IsSecureEventInputEnabled(), menuTracking: menuTracking)
    }

    /// macOS may remove unauthorized events from the requested mask.
    private func installedMask() -> CGEventMask? {
        var count: UInt32 = 0
        guard CGGetEventTapList(0, nil, &count) == .success, count > 0, count < 4096 else { return nil }
        let list = UnsafeMutablePointer<CGEventTapInformation>.allocate(capacity: Int(count))
        defer { list.deallocate() }
        let capacity = count
        guard CGGetEventTapList(capacity, list, &count) == .success else { return nil }
        let pid = ProcessInfo.processInfo.processIdentifier
        let matches = UnsafeBufferPointer(start: list, count: Int(min(count, capacity))).filter {
            $0.tappingProcess == pid && $0.tapPoint == .cgSessionEventTap && $0.options == .defaultTap && $0.enabled
        }
        guard matches.count == 1 else { return nil }
        return matches[0].eventsOfInterest
    }

    func stop() {
        if let port {
            CGEvent.tapEnable(tap: port, enable: false)
            CFMachPortInvalidate(port)
        }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        source = nil; port = nil
        resetState()
        backendLock.release()
    }

    /// A disabled Mach port can be observed before its disable callback
    /// arrives. Treat that as an interruption, not permission to restart it.
    func reconcileDisabledTap() {
        if port != nil && !isRunning && !suspending { interrupt() }
    }

    /// App changes cancel tap-alone actions. Replay only a deferred modifier
    /// which is still physically down; never execute a shortcut in the new app.
    func cancelDeferredModifiers() {
        guard !taps.isEmpty else { return }
        let mayPost = CGPreflightPostEventAccess()
        for (code, candidate) in taps where mayPost && !IsSecureEventInputEnabled() {
            if let pending = candidate.pending, CGEventSource.keyState(.hidSystemState, key: CGKeyCode(code)) {
                emit(pending, proxy: nil)
            }
        }
        taps.removeAll()
    }

    private func suspendForProtectedInput() {
        guard !suspending else { return }
        suspending = true
        if let port { CGEvent.tapEnable(tap: port, enable: false) }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.stop()
            self.suspending = false
            self.onInterrupted?()
        }
    }

    private func authorizeConsumption(startedAt: TimeInterval) -> Bool {
        if IsSecureEventInputEnabled() {
            suspendForProtectedInput()
            return false
        }
        guard AXIsProcessTrusted(), CGPreflightListenEventAccess(), CGPreflightPostEventAccess(),
              InputSafety.withinCallbackBudget(elapsed: ProcessInfo.processInfo.systemUptime - startedAt) else {
            interrupt()
            return false
        }
        return true
    }

    private func resetState() {
        // Release only output keys/buttons still held, and restore real flags.
        let physicalFlags = CGEventSource.flagsState(.hidSystemState).rawValue
        physicalFnDown = physicalFlags & Modifiers.fn != 0
        let mayPost = CGPreflightPostEventAccess()
        for (input, item) in held where mayPost {
            releaseChangedOutput(input: input, item: item, physicalFlags: physicalFlags)
        }
        // A deferred modifier may have been physically released while the
        // tap was unavailable. Never replay an obsolete modifier-down.
        for (code, candidate) in taps where mayPost && !IsSecureEventInputEnabled() {
            if let pending = candidate.pending,
               CGEventSource.keyState(.hidSystemState, key: CGKeyCode(code)) {
                emit(pending, proxy: nil)
            }
        }
        held.removeAll()
        taps.removeAll()
        remapper.reset()
        variables.removeAll()
    }

    private func releaseChangedOutput(input: Stroke, item: Held, physicalFlags: UInt64) {
        guard let output = item.output, InputSafety.needsSyntheticRelease(input: input, output: output),
              let original = CGEvent(source: nil),
              let release = makeEvent(output, phase: .up, original: original) else { return }
        release.flags = CGEventFlags(rawValue: physicalFlags)
        emit(release, proxy: nil)
    }

    private func logicalFlags(_ event: CGEvent) -> UInt64 {
        let flags = event.flags.rawValue
        guard event.type == .keyDown || event.type == .keyUp else { return flags }
        let code = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
        return KeyboardEventFlags.logical(flags, keyCode: code, physicalFnDown: physicalFnDown)
    }

    private enum Phase { case down, up, drag }
    private func input(_ type: CGEventType, _ event: CGEvent) -> (Stroke, Phase)? {
        let flags = logicalFlags(event) & Modifiers.all
        let sides = event.flags.rawValue & Modifiers.sideMask
        let code: UInt16
        let phase: Phase
        switch type {
        case .keyDown, .keyUp:
            return (Stroke(code: UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode)), modifiers: flags, sides: sides),
                    type == .keyDown ? .down : .up)
        case .leftMouseDown, .leftMouseUp, .leftMouseDragged: code = 0
        case .rightMouseDown, .rightMouseUp, .rightMouseDragged: code = 1
        case .otherMouseDown, .otherMouseUp, .otherMouseDragged: code = UInt16(truncatingIfNeeded: event.getIntegerValueField(.mouseEventButtonNumber))
        default: return nil
        }
        switch type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown: phase = .down
        case .leftMouseUp, .rightMouseUp, .otherMouseUp: phase = .up
        default: phase = .drag
        }
        return (Stroke(kind: "mouse", code: code, modifiers: flags, sides: sides), phase)
    }

    private func variable(_ name: String, app: NSRunningApplication?) -> String {
        switch name {
        case "accessibility.focused_ui_element.role_string":
            guard let app else { return "0" }
            let ax = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(ax, 0.015)
            var focused: CFTypeRef?
            guard AXUIElementCopyAttributeValue(ax, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
                  let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return "0" }
            let element = unsafeBitCast(focused, to: AXUIElement.self)
            AXUIElementSetMessagingTimeout(element, 0.015)
            var role: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role) == .success else { return "0" }
            let roleName = role as? String ?? "0"
            // Some editable controls report AXComboBox, or a non-text role
            // with a writable selected-text attribute. Fail closed for file actions.
            var settable: DarwinBoolean = false
            let settableResult = AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &settable)
            if settableResult != .success && settableResult != .attributeUnsupported && settableResult != .noValue { return "0" }
            if settableResult == .success && settable.boolValue {
                return "AXTextEditable"
            }
            if roleName == "AXComboBox" || roleName == "AXSearchField" { return "AXTextEditable" }
            return roleName
        case "system.use_fkeys_as_standard_function_keys":
            return (UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?["com.apple.keyboard.fnState"] as? Bool ?? false) ? "1" : "0"
        default: return variables[name] ?? "0"
        }
    }

    private func match(_ input: Stroke, app: NSRunningApplication?) -> RemapRule? {
        let key = Stroke(kind: input.kind, code: input.code)
        guard let candidates = index[key] else { return nil }
        var cache: [String: String] = [:]
        return candidates.first { c in
            c.matches(input, bundle: app?.bundleIdentifier ?? "", path: app?.bundleURL?.path ?? "") { name in
                if let value = cache[name] { return value }
                let value = self.variable(name, app: app)
                cache[name] = value
                return value
            }
        }?.rule
    }

    private func makeEvent(_ stroke: Stroke, phase: Phase, original: CGEvent) -> CGEvent? {
        let event: CGEvent?
        if stroke.kind == "key" {
            guard phase != .drag else { return nil }
            event = CGEvent(keyboardEventSource: syntheticSource, virtualKey: stroke.code, keyDown: phase == .down)
            event?.setIntegerValueField(.keyboardEventAutorepeat, value: original.type == .keyDown ? original.getIntegerValueField(.keyboardEventAutorepeat) : 0)
        } else {
            let kind: CGEventType
            switch (stroke.code, phase) {
            case (0,.down): kind = .leftMouseDown
            case (0,.up): kind = .leftMouseUp
            case (0,.drag): kind = .leftMouseDragged
            case (1,.down): kind = .rightMouseDown
            case (1,.up): kind = .rightMouseUp
            case (1,.drag): kind = .rightMouseDragged
            case (_, .down): kind = .otherMouseDown
            case (_, .up): kind = .otherMouseUp
            case (_, .drag): kind = .otherMouseDragged
            }
            guard let button = CGMouseButton(rawValue: UInt32(stroke.code)) else { return nil }
            event = CGEvent(mouseEventSource: syntheticSource, mouseType: kind, mouseCursorPosition: original.location, mouseButton: button)
        }
        let flags = stroke.modifiers | (stroke.sides ?? 0)
        event?.flags = CGEventFlags(rawValue: stroke.kind == "key" ? KeyboardEventFlags.encoded(flags, keyCode: stroke.code) : flags)
        event?.setIntegerValueField(.eventSourceUserData, value: marker)
        return event
    }

    private func replacement(_ output: Stroke, input: Stroke, phase: Phase, event: CGEvent) -> CGEvent? {
        if output.kind == input.kind && output.code == input.code {
            // Keep the original click count, drag fields and keyboard layout data.
            let mask = Modifiers.all | 0x207F
            event.flags = CGEventFlags(rawValue: (event.flags.rawValue & ~mask) | output.modifiers | (output.sides ?? 0))
            return event
        }
        if phase == .drag && output.kind == "key" { return nil }
        return makeEvent(output, phase: phase, original: event)
    }

    /// Post at the callback's downstream position, so multi-action and
    /// modifier sequences cannot be intercepted again by this tap.
    private func emit(_ event: CGEvent, proxy: CGEventTapProxy?) {
        event.setIntegerValueField(.eventSourceUserData, value: marker)
        if let proxy { event.tapPostEvent(proxy) }
        else { event.post(tap: .cgSessionEventTap) }
    }

    private func emitModifiers(from source: UInt64, to target: UInt64, proxy: CGEventTapProxy?) {
        for step in ModifierTransition.steps(from: source, to: target) {
            guard let event = CGEvent(keyboardEventSource: syntheticSource, virtualKey: step.code, keyDown: true) else { continue }
            event.type = .flagsChanged
            event.flags = CGEventFlags(rawValue: step.flags)
            emit(event, proxy: proxy)
        }
    }

    /// Explicit modifier events are important for global shortcut listeners,
    /// which may track modifier state rather than only the flags on a key.
    /// Restore incoming flags immediately, even when the physical key is held.
    private func deliver(_ output: Stroke, input: Stroke, phase: Phase, event: CGEvent, proxy: CGEventTapProxy?) -> CGEvent? {
        let originalFlags = logicalFlags(event)
        // Build keyboard replacements from our private event source; don't
        // repost a mutated hardware event with the original Unicode payload.
        let mapped: CGEvent?
        if output.kind == "key" && input.kind == "key" && (output.code != input.code || output.modifiers != input.modifiers || (output.sides ?? 0) != (input.sides ?? 0)) {
            mapped = makeEvent(output, phase: phase, original: event)
        } else {
            mapped = replacement(output, input: input, phase: phase, event: event)
        }
        guard let replacement = mapped else {
            // An intentionally swallowed drag for a keyboard action is the
            // only expected nil here; allocation failure must pass input.
            if phase == .drag && output.kind == "key" { return nil }
            interrupt()
            return event
        }
        guard output.kind == "key", phase != .drag else { return replacement }
        let target = ModifierTransition.normalized(output.modifiers | (output.sides ?? 0) | (originalFlags & ~(Modifiers.all | Modifiers.sideMask)), preferring: originalFlags)
        replacement.flags = CGEventFlags(rawValue: KeyboardEventFlags.encoded(target, keyCode: output.code))
        guard proxy != nil, !ModifierTransition.steps(from: originalFlags, to: target).isEmpty else { return replacement }
        emitModifiers(from: originalFlags, to: target, proxy: proxy)
        emit(replacement, proxy: proxy)
        emitModifiers(from: target, to: originalFlags, proxy: proxy)
        return nil
    }

    private func runActionProcess(executable: String, arguments: [String]) {
        DispatchQueue.global(qos: .utility).async {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            var environment = ProcessInfo.processInfo.environment
            let defaults = ["/opt/local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
            let inherited = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
            var seen = Set<String>()
            environment["PATH"] = (inherited + defaults).filter { !$0.isEmpty && seen.insert($0).inserted }.joined(separator: ":")
            environment["HOME"] = FileManager.default.homeDirectoryForCurrentUser.path
            process.environment = environment
            process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
            // Avoid collecting command output or letting a child hold a pipe open.
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try? process.run()
        }
    }

    private func execute(_ actions: [Action], extra: UInt64, original: CGEvent, proxy: CGEventTapProxy? = nil) {
        for action in actions {
            if var stroke = action.stroke, action.kind == "stroke" {
                stroke.modifiers |= extra
                let source = logicalFlags(original)
                let target = ModifierTransition.normalized(stroke.modifiers | (stroke.sides ?? 0), preferring: source)
                guard let down = makeEvent(stroke, phase: .down, original: original),
                      let up = makeEvent(stroke, phase: .up, original: original) else { continue }
                if stroke.kind == "key" {
                    emitModifiers(from: source, to: target, proxy: proxy)
                    let encoded = KeyboardEventFlags.encoded(target, keyCode: stroke.code)
                    down.flags = CGEventFlags(rawValue: encoded)
                    up.flags = CGEventFlags(rawValue: encoded)
                }
                emit(down, proxy: proxy)
                emit(up, proxy: proxy)
                if stroke.kind == "key" { emitModifiers(from: target, to: source, proxy: proxy) }
            } else if action.kind == "variable" {
                variables[action.name] = action.value
            } else if action.kind == "open" {
                let id = action.value
                DispatchQueue.main.async {
                    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return }
                    NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
                }
            } else if action.kind == "displaySleep" || action.kind == "missionControl" {
                let kind = action.kind
                runActionProcess(executable: kind == "displaySleep" ? "/usr/bin/pmset" : "/usr/bin/open",
                    arguments: kind == "displaySleep" ? ["displaysleepnow"] : ["-a", "/System/Applications/Mission Control.app"])
            } else if action.kind == "shell" {
                let command = action.value
                runActionProcess(executable: "/bin/sh", arguments: ["-c", command])
            }
        }
    }

    private func flushTaps(_ proxy: CGEventTapProxy?) {
        for candidate in taps.values {
            if let pending = candidate.pending {
                emit(pending, proxy: proxy)
            }
        }
        taps.removeAll()
    }

    private func excludesRemapping(_ app: NSRunningApplication?) -> Bool {
        menuTracking || InputSafety.excludedApplication(app?.bundleIdentifier)
    }

    private func handleModifier(_ event: CGEvent, app: NSRunningApplication?, proxy: CGEventTapProxy?, startedAt: TimeInterval) -> CGEvent? {
        let code = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
        let flags = event.flags.rawValue
        let isDown: Bool
        switch code {
        case 55: isDown = flags & 0x08 != 0
        case 54: isDown = flags & 0x10 != 0
        default: flushTaps(proxy); return event
        }
        if isDown {
            flushTaps(proxy)
            if enabled, !excludesRemapping(app),
               let rule = match(Stroke(code: code, modifiers: flags & Modifiers.all & ~Modifiers.command, sides: flags & Modifiers.sideMask), app: app),
               !rule.alone.isEmpty {
                guard authorizeConsumption(startedAt: startedAt) else { return event }
                let pending = rule.actions.first?.lazy == true ? event.copy() : nil
                taps[code] = (rule, ProcessInfo.processInfo.systemUptime, pending)
                if pending != nil { return nil }
            }
        } else {
            let candidate = taps.removeValue(forKey: code)
            flushTaps(proxy)
            if let candidate {
                let alone = enabled && !excludesRemapping(app) && ProcessInfo.processInfo.systemUptime - candidate.start <= candidate.rule.aloneTimeout
                if alone {
                    guard authorizeConsumption(startedAt: startedAt) else { return event }
                    if proxy != nil {
                        // For non-lazy taps the physical release must arrive first.
                        if candidate.pending == nil { emit(event, proxy: proxy) }
                        execute(candidate.rule.alone, extra: 0, original: event, proxy: proxy)
                        return nil
                    }
                    DispatchQueue.main.async { [weak self] in
                        self?.execute(candidate.rule.alone, extra: 0, original: event)
                    }
                    if candidate.pending != nil { return nil }
                } else if let pending = candidate.pending {
                    emit(pending, proxy: proxy)
                }
            }
        }
        return event
    }

    private func interrupt() {
        guard !interrupted else { return }
        interrupted = true
        if let port { CGEvent.tapEnable(tap: port, enable: false) }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.interrupted else { return }
            self.stop()
            self.onInterrupted?()
        }
    }

    private func process(_ type: CGEventType, _ event: CGEvent, proxy: CGEventTapProxy?) -> CGEvent? {
        let startedAt = ProcessInfo.processInfo.systemUptime
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            // Do not repeatedly re-enable a tap the OS disabled. Let physical
            // input through and allow an explicit retry from the menu.
            interrupt()
            return event
        }
        if interrupted || suspending { return event }
        if event.getIntegerValueField(.eventSourceUserData) == marker { return event }
        // A protected field may prevent the matching key-up from arriving.
        // Do not carry pending synthetic state across this transition.
        if (!held.isEmpty || !taps.isEmpty || remapper.isRemapping) && !authorizeConsumption(startedAt: startedAt) { return event }
        if type == .flagsChanged {
            if event.getIntegerValueField(.keyboardEventKeycode) == 63 {
                physicalFnDown = event.flags.rawValue & Modifiers.fn != 0
            }
            if enabled && (!taps.isEmpty || index[Stroke(code: UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode)))] != nil) {
                return handleModifier(event, app: NSWorkspace.shared.frontmostApplication, proxy: proxy, startedAt: startedAt)
            }
            return event
        }
        if type == .scrollWheel { flushTaps(proxy); return event }
        guard let (stroke, phase) = input(type, event) else { return event }
        let key = Stroke(kind: stroke.kind, code: stroke.code)
        if phase == .down {
            flushTaps(proxy)
            // A mouse-down starts a new gesture, not keyboard autorepeat.
            // Do not reuse stale click state if an earlier mouse-up was lost.
            if stroke.kind == "mouse" || event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
                if let stale = held.removeValue(forKey: key), CGPreflightPostEventAccess() {
                    releaseChangedOutput(input: key, item: stale, physicalFlags: logicalFlags(event))
                }
            }
            if stroke.kind == "mouse" {
                if stroke.code == 0 { remapper.reset() }
            }
        }
        if let prior = held[key] {
            if phase == .up { held.removeValue(forKey: key) }
            if phase == .down && !prior.repeats { return nil }
            guard let output = prior.output else { return nil }
            return deliver(output, input: stroke, phase: phase, event: event, proxy: proxy)
        }

        // Complete the existing click gesture even if scope changes mid-click.
        if stroke.kind == "mouse", stroke.code == 0, phase != .down {
            let p: ClickRemapper.Phase = phase == .up ? .up : .drag
            if remapper.shouldRemap(p, control: false, command: false, option: false, enabled: enabled, inScope: false) {
                var output = stroke
                output.modifiers = (stroke.modifiers & ~Modifiers.control) | Modifiers.command
                output.sides = (stroke.sides ?? 0) & ~Modifiers.sideBits(for: Modifiers.control)
                return replacement(output, input: stroke, phase: phase, event: event)
            }
            return event
        }
        guard phase == .down, enabled else {
            return event
        }
        let legacyClick = stroke.kind == "mouse" && stroke.code == 0 && stroke.modifiers & Modifiers.control != 0
        // Ordinary clicks and non-matching keystrokes should not perform
        // foreground-app IPC or accessibility queries in the input callback.
        guard legacyClick || index[key]?.contains(where: { $0.rule.matches(stroke) }) == true else {
            return event
        }
        let app = NSWorkspace.shared.frontmostApplication
        // Keep the editor and macOS permission/authorization UI usable.
        if excludesRemapping(app) {
            return event
        }
        let matched = match(stroke, app: app)
        guard InputSafety.withinCallbackBudget(elapsed: ProcessInfo.processInfo.systemUptime - startedAt) else {
            interrupt()
            return event
        }
        if let rule = matched {
            guard authorizeConsumption(startedAt: startedAt) else { return event }
            let extra = stroke.modifiers & ~rule.input.modifiers
            if rule.actions.count == 1, let output = rule.actions.first?.stroke {
                var output = output
                output.modifiers |= extra
                let sides = (output.sides ?? 0) | ((stroke.sides ?? 0) & Modifiers.sideBits(for: extra))
                output.sides = sides == 0 ? nil : sides
                held[key] = Held(output: output, repeats: rule.actions[0].repeats)
                return deliver(output, input: stroke, phase: phase, event: event, proxy: proxy)
            }
            held[key] = Held(output: nil, repeats: false)
            execute(rule.actions, extra: extra, original: event, proxy: proxy)
            return nil
        }

        if stroke.kind == "mouse", stroke.code == 0, legacyClick,
           authorizeConsumption(startedAt: startedAt),
           remapper.shouldRemap(.down, control: stroke.modifiers & Modifiers.control != 0,
               command: stroke.modifiers & Modifiers.command != 0, option: stroke.modifiers & Modifiers.option != 0,
               enabled: enabled, inScope: scope.contains(app?.bundleIdentifier)) {
            var output = stroke
            output.modifiers = (stroke.modifiers & ~Modifiers.control) | Modifiers.command
                output.sides = (stroke.sides ?? 0) & ~Modifiers.sideBits(for: Modifiers.control)
            return replacement(output, input: stroke, phase: phase, event: event)
        }
        return event
    }
}
