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
    var menuTracking = false {
        didSet { if menuTracking { finderAction.cancel(); actionEpoch.invalidate() } }
    }

    func clearInterruption() { interrupted = false }
    var scope = ApplicationScope(systemWide: false, identifiers: []) {
        didSet { finderAction.cancel(); actionEpoch.invalidate() }
    }
    var rules: [RemapRule] = [] {
        didSet {
            finderAction.cancel()
            actionEpoch.invalidate()
            matcher = OrderedRuleMatcher(rules)
        }
    }
    private var matcher = OrderedRuleMatcher([])
    private struct Foreground {
        let pid: pid_t
        let bundle: String
        let path: String
    }
    private let foregroundReader = BoundedFreshQuery<Foreground>(label: "com.websterwh.maccer.foreground", maximumWait: 0.025)
    private let permissionReader = BoundedFreshQuery<PermissionProbe>(label: "com.websterwh.maccer.permissions", maximumWait: 0.025)
    private let systemVariableReader = BoundedFreshQuery<String>(label: "com.websterwh.maccer.system-variable", maximumWait: 0.010)
    private let finderAction = NativeFinderAction()
    private let actionEpoch = ActionEpoch()
    private var lastPhysicalFlags: UInt64 = 0
    private var variables: [String: String] = [:]
    private var port: CFMachPort?
    private let backendLock = HIDBackendLock()
    private var source: CFRunLoopSource?
    private var remapper = ClickRemapper()
    private var physicalFnDown = false
    private var physicalOwnership = NativePhysicalOwnership()
    private var authorizedThisCallback = false
    private var callbackActive = false
    private var held: [Stroke: Held] = [:]
    private var taps: [UInt16: (rule: RemapRule, start: TimeInterval, pending: CGEvent?, pid: pid_t, epoch: UInt64)] = [:]
    private let marker = Int64(0x4D4143434552)
    private let syntheticSource = CGEventSource(stateID: .privateState)
    // Enable with MACCER_TAP_PROFILE=1 for aggregate, event-free timing in the
    // unified log. No per-key, application, rule, or focused-element data is kept.
    // Measurements are collected on the callback thread and logged by a timer.
    private var initialTimingWindow = true
    private let profileUntil = ProcessInfo.processInfo.environment["MACCER_TAP_PROFILE"] == "1"
        ? ProcessInfo.processInfo.systemUptime + 120 : 0
    private var unseenWorkloads: Set<TimingPhase> = [.typing, .modifier, .pointer, .delivery, .actions]
    private var timingWindow: UInt64 = 0
    private var timingTimer: Timer?
    private var activeProfileCallbacks = 0
    private enum TimingPhase: String, CaseIterable {
        case typing, modifier, pointer, shortcut
        case callback, incomingEventAge, secureInput, authorization, accessibilityTrust, listenPermission, postPermission
        case console, foreground, matching, focus, delivery, posting, actions
    }
    private struct PermissionProbe {
        let authorized: Bool
        let foregroundMatches: Bool
        let timings: [(TimingPhase, UInt64)]
    }
    private var timing: [TimingPhase: LatencyDistribution] = [:]
    private struct Held {
        let output: Stroke?
        let repeats: Bool
    }

    @inline(__always)
    private func timed<T>(_ phase: TimingPhase, _ body: () -> T) -> T {
        // Aggregate only; log exceptional windows by default. Detailed
        // profiling includes all windows for at most two minutes when enabled.
        let started = DispatchTime.now().uptimeNanoseconds
        let value = body()
        note(phase, since: started)
        return value
    }

    private func note(_ phase: TimingPhase, since started: UInt64) {
        let ended = DispatchTime.now().uptimeNanoseconds
        guard ended >= started else { return }
        timing[phase, default: LatencyDistribution()].record(ended - started)
    }

    private func reportTimings() {
        // AX IPC can spin a nested run loop. Never format or log while an
        // input callback is on the stack, even if its timer fires.
        guard activeProfileCallbacks == 0, !timing.isEmpty else { return }
        let exceptional = timing.values.contains { $0.overBudget > 0 }
        let firstWorkload = !unseenWorkloads.isDisjoint(with: timing.keys)
        guard ProcessInfo.processInfo.systemUptime < profileUntil || exceptional ||
                initialTimingWindow || firstWorkload else {
            timing.removeAll(keepingCapacity: true)
            return
        }
        initialTimingWindow = false
        unseenWorkloads.subtract(timing.keys)
        timingWindow &+= 1
        let window = timingWindow
        let snapshot = timing
        timing.removeAll(keepingCapacity: true)
        DispatchQueue.global(qos: .utility).async {
            let summary = TimingPhase.allCases.compactMap { phase -> String? in
                guard let stats = snapshot[phase], stats.count > 0 else { return nil }
                let mean = Double(stats.total) / Double(stats.count) / 1_000_000
                let peak = Double(stats.peak) / 1_000_000
                func upper(_ q: Double) -> Double {
                    (Double(stats.percentileUpperBound(q) ?? 0) / 1000).rounded(.up) / 1000
                }
                let p50 = upper(0.50)
                let p95 = upper(0.95)
                let p99 = upper(0.99)
                return String(format: "%@ n=%llu avg=%.3fms p50<=%.3fms p95<=%.3fms p99<=%.3fms max=%.3fms over80ms=%llu",
                              phase.rawValue, stats.count, mean, p50, p95, p99, peak, stats.overBudget)
            }
            // Keep each unified-log message below the truncation limit.
            for i in stride(from: 0, to: summary.count, by: 4) {
                let part = summary[i..<min(i + 4, summary.count)].joined(separator: "; ")
                NSLog("Maccer event-tap aggregate timing window=%llu part=%d %@", window, i / 4, part)
            }
        }
    }

    var isRunning: Bool {
        guard let port else { return false }
        return CGEvent.tapIsEnabled(tap: port)
    }

    @discardableResult
    func start() -> Bool {
#if MACCER_OFFLINE_FIXTURE
        fatalError("Offline fixtures cannot install a tap")
#else
        if isRunning { return true }
        let readiness = NativeSafetyProbe.readiness()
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
        lastPhysicalFlags = CGEventSource.flagsState(.hidSystemState).rawValue
        physicalOwnership.reset()
        CFRunLoopAddSource(CFRunLoopGetMain(), newSource, .commonModes)
        CGEvent.tapEnable(tap: newPort, enable: true)
        guard let actual = installedMask(), actual & mask == mask else {
            stop()
            return false
        }
        started = isRunning
        if started {
            let timer = Timer(timeInterval: 15, repeats: true) { [weak self] _ in
                self?.reportTimings()
            }
            timingTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
        return started
#endif
    }

    var canActivate: Bool {
        NativeSafetyProbe.canActivate(menuTracking: menuTracking)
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
        finderAction.cancel()
        actionEpoch.invalidate()
        let needsReset = port != nil || !held.isEmpty || !taps.isEmpty || remapper.isRemapping || !variables.isEmpty
        timingTimer?.invalidate()
        timingTimer = nil
        if activeProfileCallbacks == 0 { reportTimings() }
        else { DispatchQueue.main.async { [weak self] in self?.reportTimings() } }
        if let port {
            CGEvent.tapEnable(tap: port, enable: false)
            CFMachPortInvalidate(port)
        }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        source = nil; port = nil
        if needsReset { resetState() }
        backendLock.release()
    }

    /// A disabled Mach port can be observed before its disable callback
    /// arrives. Treat that as an interruption, not permission to restart it.
    func reconcileDisabledTap() {
        if port != nil && (!isRunning || !backendLock.valid()) && !suspending { interrupt() }
    }

    /// App changes cancel tap-alone actions. Replay only a deferred modifier
    /// which is still physically down; never execute a shortcut in the new app.
    func cancelDeferredModifiers() {
        finderAction.cancel()
        guard !taps.isEmpty else { return }
        let mayPost = NativeSafetyProbe.readiness().posting && !NativeSafetyProbe.secureInputActiveOrUnknown()
        for (code, candidate) in taps where mayPost {
            if let pending = candidate.pending, CGEventSource.keyState(.hidSystemState, key: CGKeyCode(code)) {
                emit(pending, proxy: nil)
            }
        }
        taps.removeAll()
    }

    /// Cancel synthetic keyboard holds when the owning application changes,
    /// but remember their physical owners until the real key-up arrives.
    /// Existing pointer gestures retain their normal release semantics.
    func applicationContextChanged() {
        actionEpoch.invalidate()
        cancelDeferredModifiers()
        let keyboardHolds = held.filter { $0.key.kind == "key" && $0.value.output != nil }
        guard !keyboardHolds.isEmpty else { return }
        guard !NativeSafetyProbe.secureInputActiveOrUnknown(), NativeSafetyProbe.readiness().posting else {
            stop()
            return
        }
        let physicalFlags = CGEventSource.flagsState(.hidSystemState).rawValue
        for (input, item) in keyboardHolds {
            releaseChangedOutput(input: input, item: item, physicalFlags: physicalFlags, force: true)
            held[input] = Held(output: nil, repeats: false)
        }
    }

    private func suspendForProtectedInput() {
        finderAction.cancel()
        actionEpoch.invalidate()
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

    private func authorizeConsumption(startedAt: TimeInterval, expectedPID: pid_t? = nil) -> Bool {
#if MACCER_OFFLINE_FIXTURE
        return !fixtureProtected && !interrupted && !suspending
#else
        guard !interrupted, !suspending, port != nil else { return false }
        var foregroundMatches = true
        let authorized = (authorizedThisCallback && expectedPID == nil) || timed(.authorization) {
            let probe = permissionReader.read(deadline: startedAt + 0.075) { deadline in
                var durations: [(TimingPhase, UInt64)] = []
                func check(_ phase: TimingPhase, _ body: () -> Bool) -> Bool {
                    guard ProcessInfo.processInfo.systemUptime < deadline else { return false }
                    let start = DispatchTime.now().uptimeNanoseconds
                    let result = body()
                    durations.append((phase, DispatchTime.now().uptimeNanoseconds - start))
                    return result
                }
                let allowed = check(.console) { ConsoleSession.inputAllowed() } &&
                    check(.accessibilityTrust) { AXIsProcessTrusted() } &&
                    check(.listenPermission) { CGPreflightListenEventAccess() } &&
                    check(.postPermission) { CGPreflightPostEventAccess() }
                let matches = expectedPID.map { pid in
                    check(.foreground) { NSWorkspace.shared.frontmostApplication?.processIdentifier == pid }
                } ?? true
                // The fresh protection check is last, after all potentially
                // blocking permission/foreground work, on the bounded worker.
                let unprotected = check(.secureInput) { !IsSecureEventInputEnabled() }
                return PermissionProbe(authorized: allowed && unprotected, foregroundMatches: matches, timings: durations)
            }
            if let probe {
                for (phase, duration) in probe.timings { timing[phase, default: LatencyDistribution()].record(duration) }
                foregroundMatches = probe.foregroundMatches
            }
            return probe?.authorized == true
        }
        guard authorized,
              !interrupted, !suspending, port != nil,
              InputSafety.withinCallbackBudget(elapsed: ProcessInfo.processInfo.systemUptime - startedAt) else {
            // A temporarily unavailable permission probe is not evidence of
            // a permanently failed event tap. Release state and wait for
            // neutral, authorized input before restarting it.
            suspendForProtectedInput()
            return false
        }
        guard foregroundMatches else { return false }
        // A single physical callback may replay a deferred modifier and then
        // consume the new shortcut. Reuse this check only inside that callback.
        authorizedThisCallback = true
        return true
#endif
    }

    private func resetState() {
        // Release only output keys/buttons still held, and restore real flags.
        let physicalFlags = CGEventSource.flagsState(.hidSystemState).rawValue
        physicalFnDown = physicalFlags & Modifiers.fn != 0
        let mayPost = NativeSafetyProbe.readiness().posting
        for (input, item) in held where mayPost {
            releaseChangedOutput(input: input, item: item, physicalFlags: physicalFlags)
        }
        // A deferred modifier may have been physically released while the
        // tap was unavailable. Never replay an obsolete modifier-down.
        let mayReplay = mayPost && !NativeSafetyProbe.secureInputActiveOrUnknown()
        for (code, candidate) in taps where mayReplay {
            if let pending = candidate.pending,
               CGEventSource.keyState(.hidSystemState, key: CGKeyCode(code)) {
                emit(pending, proxy: nil)
            }
        }
        held.removeAll()
        taps.removeAll()
        physicalOwnership.reset()
        remapper.reset()
        variables.removeAll()
    }

    private func releaseChangedOutput(input: Stroke, item: Held, physicalFlags: UInt64, force: Bool = false) {
        guard let output = item.output, force || InputSafety.needsSyntheticRelease(input: input, output: output),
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

    private func variable(_ name: String, app: Foreground?, deadline: TimeInterval) -> String? {
        switch name {
        case "accessibility.focused_ui_element.role_string":
            guard let app else { return nil }
            return timed(.focus) { FocusedElementRole.read(processID: app.pid, deadline: deadline) }
        case "system.use_fkeys_as_standard_function_keys":
            return systemVariableReader.read(deadline: deadline) { _ in
                (UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?["com.apple.keyboard.fnState"] as? Bool ?? false) ? "1" : "0"
            }
        default: return variables[name] ?? "0"
        }
    }

    private func foreground(for input: Stroke, startedAt: TimeInterval) -> Foreground? {
#if MACCER_OFFLINE_FIXTURE
        return Foreground(pid: 42, bundle: fixtureBundle, path: "/Applications/Fixture.app")
#else
        let needsPath = matcher.needsPath(for: input)
        return timed(.foreground) {
            foregroundReader.read(deadline: startedAt + 0.030) { _ in
                guard let app = NSWorkspace.shared.frontmostApplication,
                      let bundle = app.bundleIdentifier, !bundle.isEmpty else { return nil }
                return Foreground(pid: app.processIdentifier, bundle: bundle,
                                  path: needsPath ? app.bundleURL?.path ?? "" : "")
            }
        }
#endif
    }

    private func match(_ input: Stroke, app: Foreground?, startedAt: TimeInterval,
                       guardedFocus: ((RemapRule) -> String?)? = nil) -> OrderedRuleMatcher.Resolution {
        matcher.resolve(input, bundle: app?.bundle ?? "", path: app?.path ?? "", guardedFocus: guardedFocus) { name in
            self.variable(name, app: app, deadline: startedAt + 0.055)
        }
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
        timed(.posting) {
            event.setIntegerValueField(.eventSourceUserData, value: marker)
#if MACCER_OFFLINE_FIXTURE
            fixtureOutput.append(event)
#else
            if let proxy { event.tapPostEvent(proxy) }
            else { event.post(tap: .cgSessionEventTap) }
#endif
        }
    }

#if MACCER_OFFLINE_FIXTURE
    // Offline build has no tap, posting path, Finder access or executable actions.
    var fixtureBundle = "org.mozilla.firefox"
    var fixtureProtected = false
    var fixtureOutput: [CGEvent] = []
    var fixtureActions: [Action] = []
    func simulate(_ event: CGEvent) -> CGEvent? {
        fixtureOutput.removeAll()
        fixtureActions.removeAll()
        return process(event.type, event, proxy: nil)
    }
    private func downstream(_ proxy: CGEventTapProxy?) -> Bool { true }
#else
    private func downstream(_ proxy: CGEventTapProxy?) -> Bool { proxy != nil }
#endif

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
        guard downstream(proxy), !ModifierTransition.steps(from: originalFlags, to: target).isEmpty else { return replacement }
        emitModifiers(from: originalFlags, to: target, proxy: proxy)
        emit(replacement, proxy: proxy)
        emitModifiers(from: target, to: originalFlags, proxy: proxy)
        return nil
    }

    private func actionAuthorization(app: Foreground, startedAt: TimeInterval) -> () -> Bool {
        let epoch = actionEpoch, ticket = epoch.capture()
        let deadline = startedAt + 0.160
        return {
            func current() -> Bool {
                epoch.isCurrent(ticket) && ProcessInfo.processInfo.systemUptime < deadline
            }
            guard current(), ConsoleSession.current(), current(), !IsSecureEventInputEnabled(), current(),
                  AXIsProcessTrusted(), current(), CGPreflightListenEventAccess(), current(),
                  CGPreflightPostEventAccess(), current(),
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == app.pid,
                  !IsSecureEventInputEnabled() else { return false }
            return current()
        }
    }

    private func execute(_ actions: [Action], extra: UInt64, original: CGEvent,
                         proxy: CGEventTapProxy? = nil, authorization: (() -> Bool)? = nil) {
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
            } else if let authorization {
#if MACCER_OFFLINE_FIXTURE
                fixtureActions.append(action)
#else
                UserSessionActionExecutor.execute(action, valid: authorization)
#endif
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

    private func excludesRemapping(_ app: Foreground?) -> Bool {
        menuTracking || InputSafety.excludedApplication(app?.bundle)
    }

    private func handleModifier(_ event: CGEvent, previousFlags: UInt64, app: Foreground?, proxy: CGEventTapProxy?, startedAt: TimeInterval) -> CGEvent? {
        let code = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
        let flags = event.flags.rawValue
        let transition = NativePhysicalOwnership.commandTransition(code: code, previous: previousFlags, current: flags)
        if transition == .unrelated { flushTaps(proxy); return event }
        if transition == .duplicate { return taps[code]?.pending != nil ? nil : event }
        let isDown = transition == .down
        if isDown {
            flushTaps(proxy)
            if enabled, NativePhysicalOwnership.mayDeferCommand(code: code, flags: flags, neutral: physicalOwnership.isNeutral),
               let app, !excludesRemapping(app),
               case .matched(let rule) = timed(.matching, {
                   match(Stroke(code: code, modifiers: flags & Modifiers.all & ~Modifiers.command, sides: flags & Modifiers.sideMask), app: app, startedAt: startedAt)
               }),
               !rule.alone.isEmpty {
                guard authorizeConsumption(startedAt: startedAt, expectedPID: app.pid) else { return event }
                let pending = rule.actions.first?.lazy == true ? event.copy() : nil
                taps[code] = (rule, ProcessInfo.processInfo.systemUptime, pending, app.pid, actionEpoch.capture())
                if pending != nil { return nil }
            }
        } else {
            let candidate = taps.removeValue(forKey: code)
            flushTaps(proxy)
            if let candidate {
                let alone = actionEpoch.isCurrent(candidate.epoch) && enabled && !excludesRemapping(app) && app?.pid == candidate.pid &&
                    ProcessInfo.processInfo.systemUptime - candidate.start <= candidate.rule.aloneTimeout
                if alone {
                    guard authorizeConsumption(startedAt: startedAt, expectedPID: candidate.pid) else { return event }
                    let authorization = app.map { actionAuthorization(app: $0, startedAt: startedAt) }
                    if downstream(proxy) {
                        // For non-lazy taps the physical release must arrive first.
                        if candidate.pending == nil { emit(event, proxy: proxy) }
                        timed(.actions) { execute(candidate.rule.alone, extra: 0, original: event, proxy: proxy, authorization: authorization) }
                        return nil
                    }
                    let ticket = actionEpoch.capture()
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.actionEpoch.isCurrent(ticket),
                              ProcessInfo.processInfo.systemUptime < startedAt + 0.080 else { return }
                        self.execute(candidate.rule.alone, extra: 0, original: event, authorization: authorization)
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
        finderAction.cancel()
        actionEpoch.invalidate()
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
        // Remote AX and system APIs can run a nested run loop. Never let a
        // nested physical event mutate the outer callback's held state or
        // reuse its permission proof. Let the event pass and stop the tap.
        if callbackActive {
            if event.getIntegerValueField(.eventSourceUserData) != marker { interrupt() }
            return event
        }
        callbackActive = true
        defer { callbackActive = false }
        let callbackStart = DispatchTime.now().uptimeNanoseconds
        var workload: TimingPhase?
        activeProfileCallbacks += 1
        authorizedThisCallback = false
        defer {
            authorizedThisCallback = false
            let duration = DispatchTime.now().uptimeNanoseconds - callbackStart
            timing[.callback, default: LatencyDistribution()].record(duration)
            if let workload { timing[workload, default: LatencyDistribution()].record(duration) }
            activeProfileCallbacks -= 1
        }
        let startedAt = ProcessInfo.processInfo.systemUptime
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            // Do not repeatedly re-enable a tap the OS disabled. Let physical
            // input through and allow an explicit retry from the menu.
            if NativeSafetyProbe.secureInputActiveOrUnknown(deadline: startedAt + 0.012) { suspendForProtectedInput() }
            else { interrupt() }
            return event
        }
        if interrupted || suspending { return event }
        if event.getIntegerValueField(.eventSourceUserData) == marker { return event }
        switch type {
        case .flagsChanged: workload = .modifier
        case .keyDown, .keyUp: workload = .typing
        default: workload = .pointer
        }
        // Quartz timestamps are nanoseconds since system startup. Incoming
        // age includes delivery/scheduling delay before our code runs and
        // must not be reported as our callback's execution time.
        if event.timestamp > 0, event.timestamp <= callbackStart {
            timing[.incomingEventAge, default: LatencyDistribution()].record(callbackStart - event.timestamp)
        }
        // Any later meaningful physical input invalidates the pending
        // destructive transaction; normal key/modifier releases do not.
        let flags = event.flags.rawValue
        let previousFlags = lastPhysicalFlags
        if type == .flagsChanged {
            let relevant = Modifiers.all | Modifiers.sideMask
            if (flags & relevant) & ~(lastPhysicalFlags & relevant) != 0 { finderAction.cancel() }
            lastPhysicalFlags = flags
        } else if type == .keyDown || type == .leftMouseDown || type == .rightMouseDown ||
                    type == .otherMouseDown || type == .scrollWheel || type == .leftMouseDragged ||
                    type == .rightMouseDragged || type == .otherMouseDragged {
            finderAction.cancel()
        }
        // A protected field may prevent the matching key-up from arriving.
        // Check Secure Input on every event while state is pending. Permission
        // preflights are needed only before consuming/posting, rather than on
        // unrelated keys while an independent remap is held.
        if !held.isEmpty || !taps.isEmpty || remapper.isRemapping {
            if timed(.secureInput, { NativeSafetyProbe.secureInputActiveOrUnknown(deadline: startedAt + 0.012) }) {
                suspendForProtectedInput()
                return event
            }
            // A tap-alone can replay a deferred physical modifier when any
            // unrelated event arrives, so authorize before flushing it.
            if !taps.isEmpty && !authorizeConsumption(startedAt: startedAt) { return event }
        }
        if type == .flagsChanged {
            if event.getIntegerValueField(.keyboardEventKeycode) == 63 {
                physicalFnDown = event.flags.rawValue & Modifiers.fn != 0
            }
            let key = Stroke(code: UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode)))
            if enabled && (!taps.isEmpty || matcher.hasRules(for: key)) {
                let app = foreground(for: key, startedAt: startedAt)
                return handleModifier(event, previousFlags: previousFlags, app: app, proxy: proxy, startedAt: startedAt)
            }
            return event
        }
        if type == .scrollWheel { flushTaps(proxy); return event }
        guard let (stroke, phase) = input(type, event) else { return event }
        let key = Stroke(kind: stroke.kind, code: stroke.code)
        var newDown = false
        if phase == .down {
            newDown = physicalOwnership.down(key, repeat: stroke.kind == "key" && event.getIntegerValueField(.keyboardEventAutorepeat) != 0)
        } else if phase == .up {
            physicalOwnership.up(key)
        }
        if phase == .down {
            flushTaps(proxy)
            // A mouse-down starts a new gesture, not keyboard autorepeat.
            // Do not reuse stale click state if an earlier mouse-up was lost.
            if stroke.kind == "mouse" || event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
                if let stale = held[key] {
                    guard authorizeConsumption(startedAt: startedAt) else { return event }
                    held.removeValue(forKey: key)
                    releaseChangedOutput(input: key, item: stale, physicalFlags: logicalFlags(event))
                }
            }
            if stroke.kind == "mouse" {
                if stroke.code == 0 { remapper.reset() }
            }
        }
        if let prior = held[key] {
            if stroke.kind == "key" { workload = .shortcut }
            guard authorizeConsumption(startedAt: startedAt) else { return event }
            if phase == .up { held.removeValue(forKey: key) }
            if phase == .down && !prior.repeats { return nil }
            guard let output = prior.output else { return nil }
            return timed(.delivery) { deliver(output, input: stroke, phase: phase, event: event, proxy: proxy) }
        }

        // Complete the existing click gesture even if scope changes mid-click.
        if stroke.kind == "mouse", stroke.code == 0, phase != .down {
            if remapper.isRemapping && !authorizeConsumption(startedAt: startedAt) { return event }
            let p: ClickRemapper.Phase = phase == .up ? .up : .drag
            if remapper.shouldRemap(p, control: false, command: false, option: false, enabled: enabled, inScope: false) {
                var output = stroke
                output.modifiers = (stroke.modifiers & ~Modifiers.control) | Modifiers.command
                output.sides = (stroke.sides ?? 0) & ~Modifiers.sideBits(for: Modifiers.control)
                return replacement(output, input: stroke, phase: phase, event: event)
            }
            return event
        }
        // An original press that passed through cannot turn into a newly
        // mapped gesture on autorepeat or a duplicate down.
        guard phase == .down, newDown, enabled, !menuTracking else {
            return event
        }
        let legacyClick = stroke.kind == "mouse" && stroke.code == 0 && stroke.modifiers & Modifiers.control != 0 && stroke.modifiers & (Modifiers.command | Modifiers.option) == 0
        // Ordinary clicks and non-matching keystrokes should not perform
        // foreground-app IPC or accessibility queries in the input callback.
        guard legacyClick || matcher.couldMatch(stroke) else {
            return event
        }
        let app = foreground(for: stroke, startedAt: startedAt)
        // Keep the editor and macOS permission/authorization UI usable.
        if excludesRemapping(app) {
            return event
        }
        if stroke.kind == "key" { workload = .shortcut }
        var preparedDeletion: GuardedFinderAction.Prepared?
        let matched = timed(.matching) {
            match(stroke, app: app, startedAt: startedAt, guardedFocus: { _ in
                guard let app, app.bundle == "com.apple.finder" else { return nil }
                let prepared = self.finderAction.prepare(processID: app.pid, deadline: startedAt + 0.055)
                preparedDeletion = prepared
                return prepared?.snapshot.role
            })
        }
        guard InputSafety.withinCallbackBudget(elapsed: ProcessInfo.processInfo.systemUptime - startedAt) else {
            interrupt()
            return event
        }
        if case .unavailable = matched { return event }
        if case .matched(let rule) = matched {
            guard let app, authorizeConsumption(startedAt: startedAt, expectedPID: app.pid) else { return event }
            if HIDFinderDeletionPolicy.supports(rule) {
                guard let preparedDeletion else { return event }
                held[key] = Held(output: nil, repeats: false)
                finderAction.submit(preparedDeletion, startedAt: startedAt)
                return nil
            }
            let extra = stroke.modifiers & ~rule.input.modifiers
            if rule.actions.count == 1, let output = rule.actions.first?.stroke {
                var output = output
                output.modifiers |= extra
                let sides = (output.sides ?? 0) | ((stroke.sides ?? 0) & Modifiers.sideBits(for: extra))
                output.sides = sides == 0 ? nil : sides
                held[key] = Held(output: output, repeats: rule.actions[0].repeats)
                return timed(.delivery) { deliver(output, input: stroke, phase: phase, event: event, proxy: proxy) }
            }
            held[key] = Held(output: nil, repeats: false)
            let authorization = actionAuthorization(app: app, startedAt: startedAt)
            timed(.actions) { execute(rule.actions, extra: extra, original: event, proxy: proxy, authorization: authorization) }
            return nil
        }

        if stroke.kind == "mouse", stroke.code == 0, legacyClick,
           authorizeConsumption(startedAt: startedAt, expectedPID: app?.pid),
           remapper.shouldRemap(.down, control: stroke.modifiers & Modifiers.control != 0,
               command: stroke.modifiers & Modifiers.command != 0, option: stroke.modifiers & Modifiers.option != 0,
               enabled: enabled, inScope: scope.contains(app?.bundle)) {
            var output = stroke
            output.modifiers = (stroke.modifiers & ~Modifiers.control) | Modifiers.command
            output.sides = (stroke.sides ?? 0) & ~Modifiers.sideBits(for: Modifiers.control)
            return replacement(output, input: stroke, phase: phase, event: event)
        }
        return event
    }
}
