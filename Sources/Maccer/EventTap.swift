import AppKit
import Carbon
import ApplicationServices
import CoreGraphics
import MaccerCore

/// All input state is owned by the main run loop. Synthetic events carry a
/// private marker so the remapper never applies its own rules recursively.
final class EventTap {
    let diagnostics = Diagnostics()
    var enabled = true {
        didSet {
            guard oldValue != enabled else { return }
            diagnostics.log("engine enabled=\(enabled)")
            if !enabled {
                // Forward a deferred physical modifier before disabling its rule.
                for candidate in taps.values {
                    if let pending = candidate.pending { emit(pending, proxy: nil) }
                }
                taps.removeAll()
                remapper.reset()
                variables.removeAll()
                // Complete already remapped key-up events only; no new rules run.
            }
        }
    }
    var scope = ApplicationScope(systemWide: false, identifiers: [])
    var rules: [RemapRule] = [] {
        didSet {
            diagnostics.log("rules updated: \(rules.filter(\.enabled).count) enabled / \(rules.count)")
            index = Dictionary(grouping: rules.filter(\.enabled).map(CompiledRule.init)) {
                Stroke(kind: $0.rule.input.kind, code: $0.rule.input.code)
            }
        }
    }
    private var index: [Stroke: [CompiledRule]] = [:]
    private var variables: [String: String] = [:]
    private var port: CFMachPort?
    private var source: CFRunLoopSource?
    private var remapper = ClickRemapper()
    private var held: [Stroke: Held] = [:]
    private var taps: [UInt16: (rule: RemapRule, start: TimeInterval, pending: CGEvent?)] = [:]
    private final class TestCapture {
        let context: SelfTestContext
        var events: [CGEvent] = []
        var effects: [String] = []
        var matched: UUID?
        var trace: [String] = []
        init(_ context: SelfTestContext) { self.context = context }
    }
    private var testCapture: TestCapture?
    private var probeToken: Int64?
    private var probeReceived = false
    private var kittyTrace: [String]?
    private var kittyTraceTimer: Timer?
    private var kittyTraceDeadline: TimeInterval = 0
    private var kittyTraceStatus: String?
    private var kittyTraceID: UUID?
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
        guard AXIsProcessTrusted() else { diagnostics.log("event tap blocked: Accessibility not granted"); return false }
        stop()
        let events: [CGEventType] = [.keyDown, .keyUp, .flagsChanged,
            .leftMouseDown, .leftMouseUp, .leftMouseDragged,
            .rightMouseDown, .rightMouseUp, .rightMouseDragged,
            .otherMouseDown, .otherMouseUp, .otherMouseDragged, .scrollWheel]
        let mask = events.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        let callback: CGEventTapCallBack = { proxy, type, event, context in
            guard let context else { return Unmanaged.passUnretained(event) }
            let tap = Unmanaged<EventTap>.fromOpaque(context).takeUnretainedValue()
            guard let result = tap.handle(type, event, proxy: proxy) else { return nil }
            return result === event ? Unmanaged.passUnretained(event) : Unmanaged.passRetained(result)
        }
        guard let newPort = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap,
            options: .defaultTap, eventsOfInterest: mask,
            callback: callback, userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { diagnostics.log("event tap creation failed"); return false }
        guard let newSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, newPort, 0) else {
            CFMachPortInvalidate(newPort)
            return false
        }
        port = newPort
        source = newSource
        CFRunLoopAddSource(CFRunLoopGetMain(), newSource, .commonModes)
        CGEvent.tapEnable(tap: newPort, enable: true)
        let keyboardMask = [CGEventType.keyDown, .keyUp, .flagsChanged].reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        if let actual = installedMask() {
            diagnostics.log("event tap mask=0x\(String(actual, radix: 16)) expected=0x\(String(mask, radix: 16))")
            if actual & keyboardMask != keyboardMask {
                diagnostics.log("event tap missing keyboard event types; waiting for permissions")
                stop()
                return false
            }
        } else {
            diagnostics.log("event tap mask unavailable")
        }
        diagnostics.log("event tap started: \(isRunning)")
        return isRunning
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
    }

    private func resetState() {
        // Release only output keys/buttons still held, and restore real flags.
        let physicalFlags = CGEventSource.flagsState(.hidSystemState).rawValue
        for item in held.values {
            if let s = item.output, let original = CGEvent(source: syntheticSource),
               let release = makeEvent(s, phase: .up, original: original) {
                if s.kind == "key" { release.flags = CGEventFlags(rawValue: physicalFlags) }
                emit(release, proxy: nil)
            }
        }
        for candidate in taps.values {
            if let pending = candidate.pending { emit(pending, proxy: nil) }
        }
        held.removeAll()
        taps.removeAll()
        remapper.reset()
    }

    private enum Phase { case down, up, drag }
    private func input(_ type: CGEventType, _ event: CGEvent) -> (Stroke, Phase)? {
        let flags = event.flags.rawValue & Modifiers.all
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
        if let testCapture { return variables[name] ?? testCapture.context.values[name] ?? "0" }
        switch name {
        case "accessibility.focused_ui_element.role_string":
            guard let app else { return "0" }
            let ax = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(ax, 0.05)
            var focused: CFTypeRef?
            guard AXUIElementCopyAttributeValue(ax, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
                  let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return "0" }
            let element = unsafeBitCast(focused, to: AXUIElement.self)
            AXUIElementSetMessagingTimeout(element, 0.05)
            var role: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role) == .success else { return "0" }
            let roleName = role as? String ?? "0"
            // Some editable controls report AXComboBox, or a non-text role
            // with a writable selected-text attribute. Fail closed for file actions.
            var settable: DarwinBoolean = false
            if AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &settable) == .success && settable.boolValue {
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
        let tracing = diagnostics.active
        if tracing { diagnostics.log("candidates: \(candidates.count)") }
        var cache: [String: String] = [:]
        return candidates.first { c in
            let rejection: ((String) -> Void)? = tracing || testCapture != nil ? { reason in
                self.diagnostics.log("reject [\(c.rule.title)]: \(reason)")
                self.testCapture?.trace.append("reject [\(c.rule.title)]: \(reason)")
            } : nil
            return c.matches(input, bundle: self.testCapture?.context.bundle ?? app?.bundleIdentifier ?? "", path: self.testCapture?.context.path ?? app?.bundleURL?.path ?? "", rejection: rejection) { name in
                if let value = cache[name] { return value }
                let value = self.variable(name, app: app)
                cache[name] = value
                if tracing && name == "accessibility.focused_ui_element.role_string" {
                    self.diagnostics.log("focused role: \(value == "0" || value.isEmpty ? "unavailable" : value.hasPrefix("AXText") ? "text" : "non-text")")
                }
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
        event?.flags = CGEventFlags(rawValue: stroke.modifiers | (stroke.sides ?? 0))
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
        if let testCapture {
            if let copy = event.copy() { testCapture.events.append(copy) }
            return
        }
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
            diagnostics.log("generated modifier code=\(step.code) flags=0x\(String(step.flags, radix: 16))")
        }
    }

    /// Explicit modifier events are important for global shortcut listeners,
    /// which may track modifier state rather than only the flags on a key.
    /// Restore incoming flags immediately, even when the physical key is held.
    private func deliver(_ output: Stroke, input: Stroke, phase: Phase, event: CGEvent, proxy: CGEventTapProxy?) -> CGEvent? {
        let originalFlags = event.flags.rawValue
        // Build keyboard replacements from our private event source; don't
        // repost a mutated hardware event with the original Unicode payload.
        let mapped: CGEvent?
        if output.kind == "key" && input.kind == "key" && (output.code != input.code || output.modifiers != input.modifiers || (output.sides ?? 0) != (input.sides ?? 0)) {
            mapped = makeEvent(output, phase: phase, original: event)
        } else {
            mapped = replacement(output, input: input, phase: phase, event: event)
        }
        guard let replacement = mapped else { return nil }
        guard output.kind == "key", phase != .drag, proxy != nil || testCapture != nil else { return replacement }
        let target = ModifierTransition.normalized((replacement.flags.rawValue & (Modifiers.all | Modifiers.sideMask)) | (originalFlags & ~(Modifiers.all | Modifiers.sideMask)), preferring: originalFlags)
        let transitions = ModifierTransition.steps(from: originalFlags, to: target)
        guard !transitions.isEmpty else { replacement.flags = CGEventFlags(rawValue: target); return replacement }
        replacement.flags = CGEventFlags(rawValue: target)
        emitModifiers(from: originalFlags, to: target, proxy: proxy)
        emit(replacement, proxy: proxy)
        diagnostics.log("generated keyboard \(phase) code=\(output.code) flags=0x\(String(target, radix: 16))")
        emitModifiers(from: target, to: originalFlags, proxy: proxy)
        return nil
    }

    private func runActionProcess(kind: String, executable: String, arguments: [String]) {
        let session = diagnostics.active ? diagnostics.sessionID : nil
        let traceID = kittyTraceID
        let report: (String) -> Void = { [weak self] message in
            guard session != nil || traceID != nil else { return }
            DispatchQueue.main.async {
                guard let self else { return }
                if let session, self.diagnostics.sessionID == session { self.diagnostics.log(message) }
                if let traceID, self.kittyTraceID == traceID, (self.kittyTrace?.count ?? 0) < 200 {
                    self.kittyTrace?.append(message)
                }
            }
        }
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
            process.terminationHandler = { process in
                report("action \(kind): exit=\(process.terminationStatus)")
            }
            do { try process.run() }
            catch {
                let failure = error as NSError
                report("action \(kind): launch error \(failure.domain) code=\(failure.code)")
            }
        }
    }

    private func execute(_ actions: [Action], extra: UInt64, original: CGEvent, proxy: CGEventTapProxy? = nil) {
        for action in actions {
            if let testCapture, action.kind != "stroke" {
                testCapture.effects.append(action.kind)
                if action.kind == "variable" { variables[action.name] = action.value }
                continue
            }
            diagnostics.log("action: \(action.kind)" + (action.stroke.map { " " + $0.label } ?? ""))
            if var stroke = action.stroke, action.kind == "stroke" {
                stroke.modifiers |= extra
                let source = original.flags.rawValue
                let target = ModifierTransition.normalized(stroke.modifiers | (stroke.sides ?? 0), preferring: source)
                guard let down = makeEvent(stroke, phase: .down, original: original),
                      let up = makeEvent(stroke, phase: .up, original: original) else { continue }
                if stroke.kind == "key" {
                    emitModifiers(from: source, to: target, proxy: proxy)
                    down.flags = CGEventFlags(rawValue: target)
                    up.flags = CGEventFlags(rawValue: target)
                }
                emit(down, proxy: proxy)
                emit(up, proxy: proxy)
                if stroke.kind == "key" { emitModifiers(from: target, to: source, proxy: proxy) }
                diagnostics.log("generated action \(stroke.label) via \(proxy == nil ? "session post" : "event tap")")
            } else if action.kind == "variable" {
                variables[action.name] = action.value
            } else if action.kind == "open" {
                let id = action.value
                let session = diagnostics.active ? diagnostics.sessionID : nil
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else {
                        if session == self.diagnostics.sessionID { self.diagnostics.log("open action: application not found") }
                        return
                    }
                    NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { [weak self] _, error in
                        DispatchQueue.main.async {
                            guard let self, session == self.diagnostics.sessionID else { return }
                            if let error = error as NSError? {
                                self.diagnostics.log("open action: error \(error.domain) code=\(error.code)")
                            } else {
                                self.diagnostics.log("open action: success")
                            }
                        }
                    }
                }
            } else if action.kind == "displaySleep" || action.kind == "missionControl" {
                let kind = action.kind
                runActionProcess(kind: kind, executable: kind == "displaySleep" ? "/usr/bin/pmset" : "/usr/bin/open",
                    arguments: kind == "displaySleep" ? ["displaysleepnow"] : ["-a", "/System/Applications/Mission Control.app"])
            } else if action.kind == "shell" {
                let command = action.value
                runActionProcess(kind: "shell", executable: "/bin/sh", arguments: ["-c", command])
            }
        }
    }

    private func flushTaps(_ proxy: CGEventTapProxy?) {
        for candidate in taps.values {
            if let pending = candidate.pending {
                diagnostics.log("lazy modifier flushed")
                emit(pending, proxy: proxy)
            }
        }
        taps.removeAll()
    }

    private func handleModifier(_ event: CGEvent, app: NSRunningApplication?, proxy: CGEventTapProxy?) -> CGEvent? {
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
            if enabled, testCapture != nil || app?.bundleIdentifier != Bundle.main.bundleIdentifier,
               let rule = match(Stroke(code: code, modifiers: flags & Modifiers.all & ~Modifiers.command, sides: flags & Modifiers.sideMask), app: app),
               !rule.alone.isEmpty {
                testCapture?.matched = rule.id
                let pending = rule.actions.first?.lazy == true ? event.copy() : nil
                diagnostics.log("modifier candidate [\(rule.title)] lazy=\(pending != nil)")
                taps[code] = (rule, ProcessInfo.processInfo.systemUptime, pending)
                if pending != nil { return nil }
            }
        } else {
            let candidate = taps.removeValue(forKey: code)
            flushTaps(proxy)
            if let candidate {
                let alone = enabled && ProcessInfo.processInfo.systemUptime - candidate.start <= candidate.rule.aloneTimeout
                diagnostics.log("modifier release [\(candidate.rule.title)] alone=\(alone)")
                if alone {
                    if proxy != nil || testCapture != nil {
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

    func startKittyTrace(completion: @escaping (String) -> Void) {
        guard kittyTrace == nil else { return }
        kittyTrace = ["MACCER KITTY INPUT TRACE / 1",
                      "Version: \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") ?? "?")",
                      "Accessibility: \(AXIsProcessTrusted()) Input Monitoring: \(CGPreflightListenEventAccess()) Event tap: \(isRunning)",
                      "Only designated test keys in Kitty, Option+T in other apps, and action exit codes are recorded. No characters, clipboard, command bodies or terminal output. Secure input is system-wide; this does not identify which app enabled it."]
        kittyTraceStatus = nil
        kittyTraceID = UUID()
        kittyTraceDeadline = ProcessInfo.processInfo.systemUptime + 25
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] timer in
            guard let self, self.kittyTrace != nil else { timer.invalidate(); return }
            let kitty = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "net.kovidgoyal.kitty"
            let status = "Kitty foreground=\(kitty) systemWideSecureInput=\(IsSecureEventInputEnabled()) tap=\(self.isRunning) enabled=\(self.enabled)"
            if status != self.kittyTraceStatus {
                self.kittyTraceStatus = status
                self.kittyTrace?.append(status)
            }
            if ProcessInfo.processInfo.systemUptime >= self.kittyTraceDeadline {
                timer.invalidate()
                let lines = self.kittyTrace ?? []
                self.kittyTrace = nil
                self.kittyTraceID = nil
                self.kittyTraceTimer = nil
                completion(lines.joined(separator: "\n") + "\n")
            }
        }
        kittyTraceTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func handle(_ type: CGEventType, _ event: CGEvent, proxy: CGEventTapProxy?) -> CGEvent? {
        if kittyTrace != nil, type == .keyDown || type == .keyUp || type == .flagsChanged {
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            let inKitty = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "net.kovidgoyal.kitty"
            let optionT = code == 17 && event.flags.contains(.maskAlternate)
            if optionT || (inKitty && [Int64(2), 8, 6, 9, 17, 51, 117, 54, 55, 56, 58, 59, 60, 61, 62, 63].contains(code)) {
                let before = eventDescription(type, event)
                let source = event.getIntegerValueField(.eventSourceUnixProcessID)
                let markerValue = event.getIntegerValueField(.eventSourceUserData)
                let candidate = input(type, event).flatMap { match($0.0, app: NSWorkspace.shared.frontmostApplication)?.title } ?? "none"
                let result = process(type, event, proxy: proxy)
                if (kittyTrace?.count ?? 0) < 200 {
                    kittyTrace?.append("input \(before) sourcePID=\(source) marker=\(markerValue) enabled=\(enabled) candidate=\(candidate) -> \(result.map { eventDescription($0.type, $0) } ?? "suppressed or generated downstream")")
                }
                return result
            }
        }
        if let probeToken, event.getIntegerValueField(.eventSourceUserData) == probeToken,
           type == .keyUp, event.getIntegerValueField(.keyboardEventKeycode) == 90 {
            probeReceived = true
            return nil
        }
        guard diagnostics.active else { return process(type, event, proxy: proxy) }
        let inputStroke = input(type, event)?.0
        let key = inputStroke.map { Stroke(kind: $0.kind, code: $0.code) }
        let isKeyboard = type == .keyDown || type == .keyUp
        let shortcutFlags = Modifiers.control | Modifiers.command | Modifiers.option
        let relevant = key.map { key in
            held[key] != nil || (inputStroke.map { stroke in index[key]?.contains { $0.rule.matches(stroke) } ?? false } ?? false)
        } ?? false
        let ordinary = isKeyboard && !relevant &&
            (event.flags.rawValue & shortcutFlags == 0) &&
            !diagnostics.includeUnmodified
        if ordinary {
            diagnostics.omitOrdinaryKey()
            return process(type, event, proxy: proxy)
        }
        if type == .leftMouseDragged || type == .rightMouseDragged || type == .otherMouseDragged {
            return process(type, event, proxy: proxy)
        }
        let app = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "unknown"
        let before = eventDescription(type, event)
        let synthetic = event.getIntegerValueField(.eventSourceUserData) == marker
        diagnostics.log("input \(before) app=\(app) synthetic=\(synthetic) sourcePID=\(event.getIntegerValueField(.eventSourceUnixProcessID))")
        let began = ProcessInfo.processInfo.systemUptime
        let result = process(type, event, proxy: proxy)
        let elapsed = (ProcessInfo.processInfo.systemUptime - began) * 1000
        if let result {
            diagnostics.log("output \(eventDescription(result.type, result)) \(String(format: "%.2f", elapsed))ms")
        } else {
            diagnostics.log("output suppressed \(String(format: "%.2f", elapsed))ms")
        }
        return result
    }

    private func eventDescription(_ type: CGEventType, _ event: CGEvent) -> String {
        let flags = String(event.flags.rawValue, radix: 16)
        if let (stroke, phase) = input(type, event) {
            return "\(stroke.kind) \(phase) code=\(stroke.code) flags=0x\(flags)" +
                (stroke.kind == "key" ? " repeat=\(event.getIntegerValueField(.keyboardEventAutorepeat)) keyboardType=\(event.getIntegerValueField(.keyboardEventKeyboardType))" : "")
        }
        if type == .flagsChanged {
            return "modifier code=\(event.getIntegerValueField(.keyboardEventKeycode)) flags=0x\(flags)"
        }
        return "event type=\(type.rawValue) flags=0x\(flags)"
    }

    private func process(_ type: CGEventType, _ event: CGEvent, proxy: CGEventTapProxy?) -> CGEvent? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            diagnostics.log("event tap disabled type=\(type.rawValue); resetting held inputs and re-enabling")
            resetState()
            if let port { CGEvent.tapEnable(tap: port, enable: true) }
            return event
        }
        // Synthetic test input is called directly, never delivered by Quartz.
        // CGEventSource user-data can be shared by events created from the
        // same source, so don't let the production recursion guard bypass
        // an isolated test. Production events retain the original guard.
        if testCapture == nil && event.getIntegerValueField(.eventSourceUserData) == marker { return event }
        testCapture?.trace.append("process type=\(type.rawValue) marker=\(event.getIntegerValueField(.eventSourceUserData)) enabled=\(enabled)")
        if type == .flagsChanged {
            if enabled && (!taps.isEmpty || index[Stroke(code: UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode)))] != nil) {
                return handleModifier(event, app: testCapture == nil ? NSWorkspace.shared.frontmostApplication : nil, proxy: proxy)
            }
            return event
        }
        if type == .scrollWheel { flushTaps(proxy); return event }
        guard let (stroke, phase) = input(type, event) else { return event }
        let key = Stroke(kind: stroke.kind, code: stroke.code)
        if phase == .down { flushTaps(proxy) }
        if let prior = held[key] {
            diagnostics.log("held mapping phase=\(phase)")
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
            if !enabled { diagnostics.log("paused: input passed through") }
            return event
        }
        let legacyClick = stroke.kind == "mouse" && stroke.code == 0 && stroke.modifiers & Modifiers.control != 0
        guard legacyClick || index[key] != nil else {
            testCapture?.trace.append("no candidate for code=\(stroke.code) kind=\(stroke.kind)")
            diagnostics.log("no candidate"); return event
        }
        let app = testCapture == nil ? NSWorkspace.shared.frontmostApplication : nil
        // Never remap the editor itself; the shortcut recorder receives real input.
        if testCapture == nil && app?.bundleIdentifier == Bundle.main.bundleIdentifier {
            diagnostics.log("editor bypass: test shortcuts in another application"); return event
        }
        if let rule = match(stroke, app: app) {
            testCapture?.matched = rule.id
            diagnostics.log("matched [\(rule.title)] id=\(rule.id)")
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

        if legacyClick { diagnostics.log("legacy click scope=\(scope.contains(app?.bundleIdentifier))") }
        if stroke.kind == "mouse", stroke.code == 0,
           remapper.shouldRemap(.down, control: stroke.modifiers & Modifiers.control != 0,
               command: stroke.modifiers & Modifiers.command != 0, option: stroke.modifiers & Modifiers.option != 0,
               enabled: enabled, inScope: scope.contains(testCapture?.context.bundle ?? app?.bundleIdentifier)) {
            diagnostics.log("legacy Ctrl-click matched")
            var output = stroke
            output.modifiers = (stroke.modifiers & ~Modifiers.control) | Modifiers.command
                output.sides = (stroke.sides ?? 0) & ~Modifiers.sideBits(for: Modifiers.control)
            return replacement(output, input: stroke, phase: phase, event: event)
        }
        return event
    }
}


// MARK: - Temporary self-test (remove after hardware troubleshooting)
extension EventTap {
    /// Only a tagged, unmodified F20 release enters the real session tap.
    /// No key-down, click, modifier, or user-defined shortcut is posted globally.
    func runLiveProbe(completion: @escaping (String) -> Void) {
        guard isRunning, AXIsProcessTrusted(), CGPreflightPostEventAccess() else {
            completion("SKIP live session probe: event tap or posting permission unavailable")
            return
        }
        guard let event = CGEvent(keyboardEventSource: syntheticSource, virtualKey: 90, keyDown: false) else {
            completion("FAIL live session probe: could not construct event")
            return
        }
        let token = Int64.random(in: 1...Int64.max)
        probeToken = token
        probeReceived = false
        event.flags = []
        event.setIntegerValueField(.eventSourceUserData, value: token)
        event.post(tap: .cgSessionEventTap)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self else { return }
            completion(self.probeReceived
                ? "PASS live session probe: tagged F20 key-up received and consumed"
                : "FAIL live session probe: no callback received (posting/tap path)")
        }
    }

    private struct TestResult {
        var matched: UUID?
        var strokes: [String]
        var effects: [String]
        var clean: Bool
        var modifierBalance: Bool
        var trace: [String] = []
    }

    private func testStrokeDescription(_ stroke: Stroke, down: Bool) -> String {
        "\(down ? "down" : "up") \(stroke.kind) \(stroke.code) mods=0x\(String(stroke.modifiers, radix: 16))"
    }

    private func simulate(_ stroke: Stroke, context: SelfTestContext, rules: [RemapRule], enabled: Bool = true,
                          scope: ApplicationScope = ApplicationScope(systemWide: false, identifiers: []),
                          preparedIndex: [Stroke: [CompiledRule]]? = nil) -> TestResult {
        let sandbox = EventTap()
        sandbox.testCapture = TestCapture(context)
        if let preparedIndex { sandbox.index = preparedIndex }
        else { sandbox.rules = rules }
        sandbox.enabled = enabled
        sandbox.scope = scope
        guard let capture = sandbox.testCapture, let original = CGEvent(source: sandbox.syntheticSource),
              let down = sandbox.makeEvent(stroke, phase: .down, original: original),
              let up = sandbox.makeEvent(stroke, phase: .up, original: original) else {
            return TestResult(matched: nil, strokes: [], effects: [], clean: false, modifierBalance: false)
        }
        let flags = ModifierTransition.normalized(stroke.modifiers | (stroke.sides ?? 0))
        down.flags = CGEventFlags(rawValue: flags)
        up.flags = CGEventFlags(rawValue: flags)
        if stroke.kind == "key", stroke.code == 54 || stroke.code == 55 {
            let side: UInt64 = stroke.code == 55 ? 8 : 16
            down.type = .flagsChanged; up.type = .flagsChanged
            down.flags = CGEventFlags(rawValue: flags | Modifiers.command | side)
        }
        var balanced = true
        // Capture the intended input type before creating output events.
        let types: [CGEventType] = [down.type, up.type]
        for (event, type) in zip([down, up], types) {
            let start = capture.events.count
            let expectedFlags = event.flags.rawValue
            event.setIntegerValueField(.eventSourceUserData, value: 0)
            if let result = sandbox.process(type, event, proxy: nil), let copy = result.copy() {
                capture.events.append(copy)
            }
            // For non-modifier input the synthetic transitions must return to
            // the original physical flags. Modifier-only taps have other semantics.
            if event.type != .flagsChanged,
               let last = capture.events.dropFirst(start).last,
               last.type == .flagsChanged {
                let actual = last.flags.rawValue & (Modifiers.all | Modifiers.sideMask)
                let expected = ModifierTransition.normalized(expectedFlags) & (Modifiers.all | Modifiers.sideMask)
                balanced = balanced && actual == expected
            }
        }
        let strokes = capture.events.compactMap { event -> String? in
            guard let (stroke, phase) = sandbox.input(event.type, event), phase != .drag else { return nil }
            return sandbox.testStrokeDescription(stroke, down: phase == .down)
        }
        return TestResult(matched: capture.matched, strokes: strokes, effects: capture.effects,
                          clean: sandbox.held.isEmpty && sandbox.taps.isEmpty, modifierBalance: balanced, trace: capture.trace)
    }

    /// A positive and negative control must pass before trusting user rule results.
    /// This uses real CGEvent construction and the exact same sandbox as the UI.
    func selfTestControls() -> (Bool, String) {
        let context = SelfTestContext(bundle: "com.example.selftest", path: "/Applications/Example.app", values: [:])
        let input = Stroke(code: 8, modifiers: Modifiers.control)
        let output = Stroke(code: 8, modifiers: Modifiers.command)
        let rule = RemapRule(title: "Positive control", input: input, actions: [Action(stroke: output)])
        let result = simulate(input, context: context, rules: [rule])
        let positive = result.matched == rule.id && result.strokes == [testStrokeDescription(output, down: true), testStrokeDescription(output, down: false)] && result.clean && result.modifierBalance
        let paused = simulate(input, context: context, rules: [rule], enabled: false)
        let negative = paused.matched == nil && paused.strokes == [testStrokeDescription(input, down: true), testStrokeDescription(input, down: false)] && paused.clean
        let mouse = Stroke(kind: "mouse", modifiers: Modifiers.control)
        let cmdMouse = Stroke(kind: "mouse", modifiers: Modifiers.command)
        let click = simulate(mouse, context: context, rules: [], scope: ApplicationScope(systemWide: true, identifiers: []))
        let clickOK = click.strokes == [testStrokeDescription(cmdMouse, down: true), testStrokeDescription(cmdMouse, down: false)] && click.clean
        let shell = RemapRule(title: "Dry-run control", input: input, actions: [Action(kind: "shell", value: "/usr/bin/false")])
        let dry = simulate(input, context: context, rules: [shell])
        let dryOK = dry.matched == shell.id && dry.effects == ["shell"] && dry.strokes.isEmpty && dry.clean
        let fnInput = Stroke(code: 2, modifiers: Modifiers.command)
        let fnOutput = Stroke(code: 103, modifiers: Modifiers.fn)
        let fnRule = RemapRule(title: "Fn restoration control", input: fnInput, actions: [Action(stroke: fnOutput)])
        let fnResult = simulate(fnInput, context: context, rules: [fnRule])
        let fnOK = fnResult.matched == fnRule.id && fnResult.strokes == [testStrokeDescription(fnOutput, down: true), testStrokeDescription(fnOutput, down: false)] && fnResult.clean && fnResult.modifierBalance
        let fnControlOutput = Stroke(code: 123, modifiers: Modifiers.fn | Modifiers.control)
        let fnControlRule = RemapRule(title: "Fn+Control restoration control", input: fnInput, actions: [Action(stroke: fnControlOutput)])
        let fnControlResult = simulate(fnInput, context: context, rules: [fnControlRule])
        let fnControlOK = fnControlResult.matched == fnControlRule.id && fnControlResult.strokes == [testStrokeDescription(fnControlOutput, down: true), testStrokeDescription(fnControlOutput, down: false)] && fnControlResult.clean && fnControlResult.modifierBalance
        let report = [
            "\(fnOK ? "PASS" : "FAIL") Fn modifier restoration",
            "\(fnControlOK ? "PASS" : "FAIL") Fn+Control modifier restoration",
            "\(positive ? "PASS" : "FAIL") positive control Ctrl+C -> Cmd+C: \(result.strokes.joined(separator: ", "))",
            "\(negative ? "PASS" : "FAIL") paused negative control: \(paused.strokes.joined(separator: ", "))",
            "\(clickOK ? "PASS" : "FAIL") positive control legacy Ctrl-click: \(click.strokes.joined(separator: ", "))",
            "\(dryOK ? "PASS" : "FAIL") dry-run action capture: \(dry.effects.joined(separator: ", "))",
            "Trace: " + (result.trace + click.trace + dry.trace).joined(separator: " | ")
        ].joined(separator: "\n")
        return (positive && negative && clickOK && dryOK && fnOK && fnControlOK, report)
    }

    func selfTestReport(liveProbe: String) -> String {
        let info = Bundle.main.infoDictionary
        var lines = [
            "MACCER TEMPORARY SELF-TEST / 1",
            "Version: \(info?["CFBundleShortVersionString"] ?? "?") (\(info?["CFBundleVersion"] ?? "?"))",
            "macOS: \(ProcessInfo.processInfo.operatingSystemVersionString)",
            "Accessibility: \(AXIsProcessTrusted())",
            "Input Monitoring: \(CGPreflightListenEventAccess())",
            "Event posting: \(CGPreflightPostEventAccess())",
            "Event tap: \(isRunning)",
            "Master remapping enabled: \(enabled)",
            "Rules: \(rules.filter(\.enabled).count) enabled / \(rules.count)",
            "Ctrl-click scope: \(scope.systemWide ? "system-wide" : "selected apps (\(scope.identifiers.count))")",
            liveProbe,
            "All shortcut tests below run through a separate EventTap instance with synthetic app/focus contexts.",
            "No real shortcuts, shell commands, app launches, file deletion or display sleep are executed.",
            "Physical keyboard/HID delivery, real app response, shell exit status and real AX focus are NOT verified.",
            ""
        ]
        let otherRemappers = NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier).filter {
            let id = $0.lowercased()
            return ["karabiner", "hammerspoon", "bettertouchtool", "keyboardmaestro"].contains { id.contains($0) }
        }
        lines.append("Other visible remappers: \(otherRemappers.isEmpty ? "none detected (background helpers may remain)" : otherRemappers.joined(separator: ", "))")
        lines.append("Kitty application installed: \(NSWorkspace.shared.urlForApplication(withBundleIdentifier: "net.kovidgoyal.kitty") != nil)")
        lines.append("Kitty CLI at standard app path: \(FileManager.default.isExecutableFile(atPath: "/Applications/kitty.app/Contents/MacOS/kitten"))")
        lines.append("Secure keyboard input currently enabled: \(IsSecureEventInputEnabled()) (check during Kitty foreground testing)")
        lines.append("")
        let (controlsOK, controlReport) = selfTestControls()
        lines.append("--- Harness validation ---")
        lines.append(controlReport)
        if !controlsOK {
            lines.append("SELF-TEST INVALID: positive/negative control failed. No user rules were graded.")
            return lines.joined(separator: "\n") + "\n"
        }
        lines.append("")
        var passes = 0, failures = 0, skips = 0, shadowed = 0
        func record(_ ok: Bool, _ name: String, _ details: String = "") {
            if ok { passes += 1 } else { failures += 1 }
            lines.append("\(ok ? "PASS" : "FAIL") \(name)\(details.isEmpty ? "" : " — " + details)")
        }
        for (index, rule) in rules.enumerated() {
            let label = "#\(index + 1) [\(rule.categoryName)] \(rule.title)"
            guard rule.enabled else { skips += 1; lines.append("SKIP \(label) — disabled"); continue }
            guard let context = SelfTestContext.find(for: rule) else {
                skips += 1; lines.append("SKIP \(label) — no synthetic context satisfies conditions"); continue
            }
            let modifier = rule.input.kind == "key" && KeyCodes.isModifier(rule.input.code)
            let actions = modifier ? rule.alone : rule.actions
            let expected = actions.compactMap(\.stroke).flatMap { s in
                [testStrokeDescription(s, down: true), testStrokeDescription(s, down: false)]
            }
            let effects = actions.filter { $0.kind != "stroke" }.map(\.kind)
            let result = simulate(rule.input, context: context, rules: [rule])
            let ok = result.matched == rule.id && result.strokes == expected && result.effects == effects && result.clean && result.modifierBalance
            record(ok, label, "app=\(context.bundle) input=\(rule.input.label) expected=\(expected.joined(separator: ", ")) actual=\(result.strokes.joined(separator: ", ")) effects=\(result.effects.joined(separator: ",")) dry-run=\(!effects.isEmpty) cleanup=\(result.clean) modifiersRestored=\(result.modifierBalance)")
            if !ok { lines.append("  Trace: " + result.trace.joined(separator: " | ")) }
            // Test real priority as well, without altering the live config.
            let ordered = simulate(rule.input, context: context, rules: rules, preparedIndex: self.index)
            if ordered.matched != rule.id {
                shadowed += 1
                let winner = rules.first { $0.id == ordered.matched }?.title ?? "(none)"
                lines.append("NOTE priority #\(index + 1): first match is \(winner) in this context")
            } else {
                record(ordered.strokes == expected && ordered.effects == effects && ordered.clean && ordered.modifierBalance, "priority #\(index + 1)")
            }
        }

        lines.append("\n--- Regression scenarios using the installed rules ---")
        let kitty = SelfTestContext(bundle: "net.kovidgoyal.kitty", path: "/Applications/kitty.app", values: ["accessibility.focused_ui_element.role_string": "AXTextArea"])
        for (name, code, flags) in [("Kitty Ctrl+D", UInt16(2), Modifiers.control), ("Kitty Ctrl+C", 8, Modifiers.control), ("Kitty Ctrl+Z", 6, Modifiers.control), ("Kitty Backspace", 51, UInt64(0))] {
            let stroke = Stroke(code: code, modifiers: flags)
            let result = simulate(stroke, context: kitty, rules: rules, preparedIndex: self.index)
            let expected = [testStrokeDescription(stroke, down: true), testStrokeDescription(stroke, down: false)]
            record(result.strokes == expected && result.effects.isEmpty && result.clean, name, "expected unchanged; actual=\(result.strokes.joined(separator: ", ")); effects=\(result.effects.joined(separator: ","))")
        }
        for (name, code) in [("Kitty Ctrl+Shift+C", UInt16(8)), ("Kitty Ctrl+Shift+V", UInt16(9))] {
            let input = Stroke(code: code, modifiers: Modifiers.control | Modifiers.shift)
            let result = simulate(input, context: kitty, rules: rules, preparedIndex: self.index)
            let command = Stroke(code: code, modifiers: Modifiers.command)
            let valid = [input, command].contains { expected in
                result.strokes == [testStrokeDescription(expected, down: true), testStrokeDescription(expected, down: false)]
            }
            record(valid && result.effects.isEmpty && result.clean && result.modifierBalance, name,
                   "native or Cmd equivalent; actual=\(result.strokes.joined(separator: ", "))")
        }
        let finderText = SelfTestContext(bundle: "com.apple.finder", path: "/System/Library/CoreServices/Finder.app", values: ["accessibility.focused_ui_element.role_string": "AXTextField"])
        for (name, code, flags) in [("Finder text-field Backspace", UInt16(51), UInt64(0)), ("Finder text-field Shift+Backspace", 51, Modifiers.shift)] {
            let stroke = Stroke(code: code, modifiers: flags)
            let result = simulate(stroke, context: finderText, rules: rules, preparedIndex: self.index)
            let expected = [testStrokeDescription(stroke, down: true), testStrokeDescription(stroke, down: false)]
            record(result.strokes == expected && result.effects.isEmpty && result.clean, name, "expected unchanged; actual=\(result.strokes.joined(separator: ", ")); effects=\(result.effects.joined(separator: ","))")
        }
        let browser = SelfTestContext(bundle: "org.mozilla.nightly", path: "/Applications/Firefox Nightly.app", values: [:])
        for stroke in [Stroke(code: 8, modifiers: Modifiers.control), Stroke(code: 9, modifiers: Modifiers.command), Stroke(kind: "mouse", modifiers: Modifiers.control)] {
            let result = simulate(stroke, context: browser, rules: rules, enabled: false, scope: scope, preparedIndex: self.index)
            record(result.matched == nil && result.effects.isEmpty && result.strokes == [testStrokeDescription(stroke, down: true), testStrokeDescription(stroke, down: false)] && result.clean,
                   "paused \(stroke.label)", "expected unchanged")
        }
        let click = Stroke(kind: "mouse", modifiers: Modifiers.control)
        let result = simulate(click, context: browser, rules: [], scope: ApplicationScope(systemWide: true, identifiers: []))
        let cmdClick = Stroke(kind: "mouse", modifiers: Modifiers.command)
        record(result.strokes == [testStrokeDescription(cmdClick, down: true), testStrokeDescription(cmdClick, down: false)], "legacy Ctrl-click system-wide")
        lines.append("\nSUMMARY: \(passes) passed, \(failures) failed, \(skips) skipped, \(shadowed) priority notes. Live probe reported separately.")
        return lines.joined(separator: "\n") + "\n"
    }
}
