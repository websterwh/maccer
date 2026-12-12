import AppKit
import Carbon
import ApplicationServices
import CoreGraphics
import ServiceManagement
import UniformTypeIdentifiers
import MaccerCore
import MaccerUserActions
import SwiftUI
import Darwin

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let tap = EventTap()
    private let updater = ReleaseUpdater()
    private let autoInstallItem = NSMenuItem(title: "Automatically install updates", action: #selector(toggleAutoInstall(_:)), keyEquivalent: "")
    private var instanceLock: Int32 = -1
    private let ruleStore = RuleStore()
    private var settingsWindow: NSWindow?
    private var permissionRetry: Timer?
    private var healthGate = LatestQueryGate()
    private let healthQueue = DispatchQueue(label: "com.websterwh.maccer.native-health", qos: .userInitiated)
    private var healthStatus: NativeSafetyProbe.Health?
    private let permissionSectionStart = NSMenuItem.separator()
    private let permissionSectionEnd = NSMenuItem.separator()
    private let permissionHelp = NSMenuItem(title: "Permissions", action: nil, keyEquivalent: "")
    private let permissionMenu = NSMenu(title: "Permissions")
    private let retry = NSMenuItem(title: "Retry Event Tap", action: #selector(retryTap), keyEquivalent: "")
    private var menuTracking = false
    private var loginState: SMAppService.Status = .notRegistered
    private var scopeMenuSignature: String?
    private var permissionMenuSignature: String?
    // Automation is optional for native remapping. Never ask for consent
    // while opening a menu, starting the app, or processing an input event.
    private var finderAutomationStatus: OSStatus?
    private var finderAutomationChecking = false
    private var finderAutomationRequesting = false
    private let finderAutomationQueue = DispatchQueue(label: "com.websterwh.maccer.automation-permission", qos: .utility)
    private var sessionActive = true
    private var sleeping = false
    private var previewRecovery: HIDPreviewRecovery?
    private var previewTimer: Timer?
    private var sessionPermit: HIDSessionPermit?
    private var actionBroker: HIDUserActionBroker?
    private let externalModeItem = NSMenuItem(title: "Use external HID remapper…", action: #selector(toggleExternalMode), keyEquivalent: "")
    private let independentHIDItem = NSMenuItem(title: "Independent HID preview…", action: #selector(toggleIndependentHID), keyEquivalent: "")
    private var independentHIDMode: Bool { defaults.bool(forKey: "independentHIDPreview") }
    private var externalMode: Bool { independentHIDMode || defaults.bool(forKey: "externalHIDMode") }
    private let defaults = UserDefaults.standard
    private var statusItem: NSStatusItem!
    private let status = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let enabled = NSMenuItem(title: "Enable remapping", action: #selector(toggleEnabled), keyEquivalent: "")
    private let scopeItem = NSMenuItem(title: "Apply to", action: nil, keyEquivalent: "")
    private let scopeMenu = NSMenu(title: "Apply to")
    private var selectedApps: [String: String] = [:]
    private let login = NSMenuItem(title: "Launch at login", action: #selector(toggleLogin), keyEquivalent: "")
    private let loginSettings = NSMenuItem(title: "Open Login Items Settings", action: #selector(openLoginSettings), keyEquivalent: "")
    private var loginAgent: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/com.websterwh.maccer.login.plist")
    }
    private var fallbackLoginEnabled: Bool { FileManager.default.fileExists(atPath: loginAgent.path) }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Maccer")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            instanceLock = open(directory.appendingPathComponent("instance.lock").path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard instanceLock >= 0, flock(instanceLock, LOCK_EX | LOCK_NB) == 0 else {
                NSApplication.shared.terminate(nil); return
            }
        } catch { NSApplication.shared.terminate(nil); return }
        defaults.register(defaults: ["enabled": true, "systemWide": false, "automaticUpdateChecks": true, "automaticUpdateInstall": false])
        tap.enabled = defaults.bool(forKey: "enabled")
        tap.onInterrupted = { [weak self] in self?.checkPermissions() }
        updater.installationAllowed = { [weak self] in self.map { !$0.independentHIDMode && $0.sessionActive && !$0.sleeping } ?? false }
        tap.rules = ruleStore.rules
        ruleStore.onChange = { [weak self] rules in
            guard let self else { return }
            self.revokeHIDSession()
            self.tap.cancelDeferredModifiers()
            self.tap.rules = rules
            self.refreshMenu()
        }
        selectedApps = defaults.dictionary(forKey: "selectedApps") as? [String: String] ?? [:]
        updateScope()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "cursorarrow.click", accessibilityDescription: "Maccer")
        statusItem.button?.image?.isTemplate = true

        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        status.isEnabled = false
        menu.addItem(status)
        menu.addItem(.separator())
        enabled.target = self
        menu.addItem(enabled)
        let backend = NSMenuItem(title: "Input backend", action: nil, keyEquivalent: "")
        let backendMenu = NSMenu(title: "Input backend")
        backendMenu.autoenablesItems = false
        independentHIDItem.target = self
        backendMenu.addItem(independentHIDItem)
        externalModeItem.target = self
        backendMenu.addItem(externalModeItem)
        add("Export enabled rules for Karabiner…", #selector(exportKarabiner), to: backendMenu)
        backend.submenu = backendMenu
        menu.addItem(backend)
        scopeMenu.autoenablesItems = false
        scopeItem.submenu = scopeMenu
        menu.addItem(scopeItem)
        login.target = self
        menu.addItem(login)
        loginSettings.target = self
        menu.addItem(loginSettings)
        menu.addItem(.separator())
        add("Settings…", #selector(showSettings), to: menu, key: ",")
        menu.addItem(permissionSectionStart)
        retry.target = self
        permissionMenu.autoenablesItems = false
        permissionHelp.submenu = permissionMenu
        menu.addItem(permissionHelp)
        menu.addItem(permissionSectionEnd)
        let updatesItem = NSMenuItem(title: "Updates", action: nil, keyEquivalent: "")
        let updatesMenu = NSMenu(title: "Updates")
        updatesMenu.autoenablesItems = false
        add("Check for updates…", #selector(checkUpdates), to: updatesMenu)
        let auto = NSMenuItem(title: "Automatically check for updates", action: #selector(toggleUpdates(_:)), keyEquivalent: "")
        auto.target = self
        auto.state = defaults.bool(forKey: "automaticUpdateChecks") ? .on : .off
        updatesMenu.addItem(auto)
        autoInstallItem.target = self
        updatesMenu.addItem(autoInstallItem)
        add("Update status…", #selector(showUpdateStatus), to: updatesMenu)
        if (try? LocalSigning.fingerprint(Bundle.main.bundleURL)) == nil && LocalSigning.rememberedFingerprint != nil {
            add("Forget remembered local signing identity", #selector(forgetSigningIdentity(_:)), to: updatesMenu)
        }
        updatesItem.submenu = updatesMenu
        menu.addItem(updatesItem)
        configureUpdater()
        menu.addItem(.separator())
        add("Quit Maccer", #selector(quit), to: menu, key: "q")
        statusItem.menu = menu

        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(workspaceActivated(_:)), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(workspaceActivated(_:)), name: NSWorkspace.didWakeNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(workspaceWillSleep(_:)), name: NSWorkspace.willSleepNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(workspaceSessionChanged(_:)), name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(workspaceSessionChanged(_:)), name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        if independentHIDMode { beginPreviewRecovery(window: 0) }
        refreshLoginState()
        refreshFinderAutomationStatus()
        checkPermissions()
    }

    func applicationWillTerminate(_ notification: Notification) {
        permissionRetry?.invalidate()
        previewTimer?.invalidate()
        revokeHIDSession()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        tap.stop()
        if instanceLock >= 0 { close(instanceLock); instanceLock = -1 }
    }

    @objc private func checkUpdates() { updater.check(manual: true) }
    @objc private func toggleUpdates(_ sender: NSMenuItem) {
        let value = !defaults.bool(forKey: "automaticUpdateChecks")
        defaults.set(value, forKey: "automaticUpdateChecks")
        sender.state = value ? .on : .off
        configureUpdater()
    }

    private func configureUpdater() {
        let checks = defaults.bool(forKey: "automaticUpdateChecks")
        let install = defaults.bool(forKey: "automaticUpdateInstall")
        autoInstallItem.state = install ? .on : .off
        autoInstallItem.isEnabled = checks
        updater.configure(automatic: checks, installAutomatically: install)
    }

    @objc private func showUpdateStatus() { updater.showStatus() }

    @objc private func forgetSigningIdentity(_ sender: NSMenuItem) {
        LocalSigning.forgetRememberedIdentity()
        sender.isHidden = true
    }

    @objc private func toggleAutoInstall(_ sender: NSMenuItem) {
        guard defaults.bool(forKey: "automaticUpdateChecks") else { return }
        let value = !defaults.bool(forKey: "automaticUpdateInstall")
        if value {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "Automatically install verified updates?"
            alert.informativeText = "Maccer will download, verify, and restart itself to install new stable releases when input is idle. Local signing and signature verification remain required. Keychain or macOS privacy permissions may still require your attention."
            alert.addButton(withTitle: "Enable automatic installation")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        defaults.set(value, forKey: "automaticUpdateInstall")
        configureUpdater()
    }

    private func add(_ title: String, _ action: Selector, to menu: NSMenu, key: String = "") {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        menu.addItem(item)
    }

    func menuWillOpen(_ menu: NSMenu) {
        tap.menuTracking = true
        // The login status is refreshed off the input run loop.
        refreshLoginState()
        refreshFinderAutomationStatus()
        checkPermissions()
        menuTracking = true
    }

    func menuDidClose(_ menu: NSMenu) {
        menuTracking = false
        tap.menuTracking = false
        DispatchQueue.main.async { [weak self] in self?.checkPermissions() }
    }

    @objc private func workspaceWillSleep(_ notification: Notification) {
        sleeping = true
        revokeHIDSession()
        tap.stop()
    }

    @objc private func workspaceSessionChanged(_ notification: Notification) {
        sessionActive = notification.name == NSWorkspace.sessionDidBecomeActiveNotification
        if !sessionActive { revokeHIDSession() }
        checkPermissions()
    }

    @objc private func workspaceActivated(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if notification.name == NSWorkspace.didWakeNotification {
                self.sleeping = false
                self.updater.checkIfDue()
            }
            self.tap.applicationContextChanged()
            self.checkPermissions()
        }
    }

    private func checkPermissions() {
        guard statusItem != nil else { return }
        if externalMode || !tap.enabled || tap.interrupted || sleeping || !sessionActive {
            tap.stop()
            permissionRetry?.invalidate(); permissionRetry = nil
        } else if permissionRetry == nil {
            // Keep a lightweight health check while native remapping is
            // enabled. Sampling is off the input run loop, including the
            // ordinary healthy tick, so revocation without input is noticed.
            let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
                guard let self else { return }
                guard !self.menuTracking else { return }
                if let token = self.healthGate.request() { self.sampleHealth(token) }
            }
            timer.tolerance = 0.5
            permissionRetry = timer
            RunLoop.main.add(timer, forMode: .default)
        }
        refreshMenu()
        if let token = healthGate.request() { sampleHealth(token) }
    }

    private func sampleHealth(_ token: UInt64) {
        healthQueue.async { [weak self] in
            let result = NativeSafetyProbe.health()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                switch self.healthGate.complete(token) {
                case .ignored: return
                case .superseded(let next): self.sampleHealth(next); return
                case .accepted: break
                }
                // A main-run-loop stall must not turn old status into
                // current permission. Start() still independently checks
                // neutral input and permissions before creating a tap.
                let fresh = result.flatMap {
                    ProcessInfo.processInfo.systemUptime - $0.observedAt <= 0.100 ? $0 : nil
                }
                let old = self.healthStatus
                let running = self.tap.isRunning
                self.healthStatus = fresh
                if !self.externalMode && self.tap.enabled && !self.tap.interrupted &&
                    !self.sleeping && self.sessionActive {
                    if fresh?.readiness.authorized == true && fresh?.protected == false {
                        self.tap.reconcileDisabledTap()
                        if !self.tap.interrupted && !self.tap.isRunning { _ = self.tap.start() }
                    } else {
                        self.tap.stop()
                    }
                }
                if old?.protected != fresh?.protected || running != self.tap.isRunning ||
                    old?.readiness.accessibility != fresh?.readiness.accessibility ||
                    old?.readiness.listening != fresh?.readiness.listening ||
                    old?.readiness.posting != fresh?.readiness.posting {
                    self.refreshMenu()
                }
            }
        }
    }

    private func refreshMenu() {
        // Rebuilding submenus while the menu is tracking can invalidate the
        // user's current click or selected item.
        guard !menuTracking else { return }
        // Menu state is a display snapshot only. Never run potentially slow
        // permission/foreground/key-state IPC while rebuilding menu items.
        let statusReadiness = healthStatus?.readiness ?? RemappingReadiness(accessibility: false, listening: false, posting: false)
        let ax = statusReadiness.accessibility
        let listen = statusReadiness.listening
        let post = statusReadiness.posting
        let protected = tap.isRunning && (healthStatus?.protected ?? true)
        if independentHIDMode {
            status.title = previewRecovery?.observedHelper == true ? "Independent HID preview — hardware session" : "Independent HID preview — awaiting authorization"
        } else if externalMode {
            status.title = "External HID remapper selected — Maccer tap stopped"
        } else if !tap.enabled {
            status.title = "Remapping paused"
        } else if tap.interrupted {
            status.title = "Remapping stopped — retry in Permissions"
        } else if sleeping || !sessionActive {
            status.title = "Remapping suspended"
        } else if !tap.isRunning {
            status.title = healthStatus == nil ? "Checking input permissions" : !ax ? "Accessibility permission required" : !listen ? "Input Monitoring permission required" : !post ? "Event posting permission required" : "Waiting for idle input — retry in Permissions"
        } else {
            if !post {
                status.title = "Event posting permission required"
            } else if !tap.enabled {
                status.title = "Remapping paused"
            } else if !tap.scope.systemWide && selectedApps.isEmpty && !ruleStore.rules.contains(where: \.enabled) {
                status.title = "Choose applications to enable remapping"
            } else if protected {
                status.title = "Secure Input — keyboard remaps may be unavailable"
            } else {
                status.title = "Remapping active"
            }
        }
        enabled.title = tap.enabled ? "Pause remapping" : "Resume remapping"
        enabled.state = .off
        enabled.isEnabled = !externalMode
        scopeItem.isEnabled = !externalMode
        externalModeItem.title = defaults.bool(forKey: "externalHIDMode") ? "Return to native Maccer…" : "Use external HID remapper…"
        externalModeItem.state = defaults.bool(forKey: "externalHIDMode") ? .on : .off
        externalModeItem.isEnabled = !independentHIDMode
        independentHIDItem.title = independentHIDMode ? "End HID preview — return to native" : "Independent HID preview…"
        independentHIDItem.state = independentHIDMode ? .on : .off
        independentHIDItem.isEnabled = independentHIDMode || !defaults.bool(forKey: "externalHIDMode")
        scopeItem.title = tap.scope.systemWide ? "Ctrl-click scope: System-wide" : "Ctrl-click scope: Selected apps (\(selectedApps.count))"
        let scopeSignature = String(tap.scope.systemWide) + "|" + selectedApps.sorted { $0.key < $1.key }.map { $0.key + "=" + $0.value }.joined(separator: "|")
        if scopeMenuSignature != scopeSignature {
            scopeMenuSignature = scopeSignature
            rebuildScopeMenu()
        }
        permissionHelp.isHidden = externalMode
        permissionSectionStart.isHidden = externalMode
        permissionSectionEnd.isHidden = externalMode
        permissionHelp.title = ax && listen && post ? "Permissions — Granted" : "Permissions — Attention needed"
        let permissionSignature = [ax, listen, post, tap.isRunning, tap.enabled].map { $0 ? "1" : "0" }.joined()
            + "|" + String(finderAutomationStatus ?? -1) + "|" + String(finderAutomationRequesting)
        if permissionMenuSignature != permissionSignature {
            permissionMenuSignature = permissionSignature
            rebuildPermissionMenu(ax: ax, listen: listen, post: post)
        }
        let nativeStatus = loginState
        login.state = fallbackLoginEnabled || nativeStatus == .enabled ? .on : (nativeStatus == .requiresApproval ? .mixed : .off)
        login.title = fallbackLoginEnabled ? "Launch at login (LaunchAgent)" : "Launch at login"
        login.isEnabled = true
        loginSettings.isHidden = nativeStatus != .requiresApproval
        let needsAttention = !externalMode && (!ax || !post || !listen || (tap.enabled && (!tap.isRunning || protected)))
        let symbol = needsAttention ? "exclamationmark.triangle" : "cursorarrow.click"
        statusItem.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Maccer: " + status.title)
        statusItem.button?.image?.isTemplate = true
        statusItem.button?.toolTip = "Maccer: " + status.title
    }

    private func refreshFinderAutomationStatus() {
        guard !finderAutomationChecking, !finderAutomationRequesting, !independentHIDMode else { return }
        finderAutomationChecking = true
        finderAutomationQueue.async { [weak self] in
            let result = FinderSelectionAuthority.automationStatus()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.finderAutomationChecking = false
                if !self.finderAutomationRequesting { self.finderAutomationStatus = result }
                self.refreshMenu()
            }
        }
    }

    @objc private func requestFinderAutomation() {
        guard !finderAutomationRequesting, !externalMode, sessionActive, !sleeping else { return }
        finderAutomationRequesting = true
        refreshMenu()
        // This is the only invocation of the prompting API, reached by an
        // explicit menu click. Existing denials open System Settings instead.
        finderAutomationQueue.async { [weak self] in
            let before = FinderSelectionAuthority.automationStatus()
            let result = before == -1744 ? FinderSelectionAuthority.requestAutomationConsent() : before
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.finderAutomationRequesting = false
                self.finderAutomationStatus = result
                if result == -1743, let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
                    NSWorkspace.shared.open(url)
                }
                self.refreshMenu()
            }
        }
    }

    private func rebuildPermissionMenu(ax: Bool, listen: Bool, post: Bool) {
        permissionMenu.removeAllItems()
        for (name, granted) in [
            ("Accessibility", ax), ("Input Monitoring", listen),
            ("Event posting", post)
        ] {
            let row = NSMenuItem(title: name + (granted ? ": Granted" : ": Not available"), action: nil, keyEquivalent: "")
            row.state = granted ? .on : .off
            row.isEnabled = false
            permissionMenu.addItem(row)
        }
        let tapRow = NSMenuItem(title: tap.isRunning ? "Event tap: Running" : !tap.enabled ? "Event tap: Paused" : "Event tap: Stopped", action: nil, keyEquivalent: "")
        tapRow.isEnabled = false
        permissionMenu.addItem(tapRow)
        permissionMenu.addItem(.separator())
        add("Accessibility settings…", #selector(requestPermission), to: permissionMenu)
        add("Input Monitoring settings…", #selector(requestInputPermission), to: permissionMenu)
        // A single optional permission entry, not a new top-level control.
        let finderTitle: String
        switch finderAutomationStatus {
        case 0: finderTitle = "Finder Automation: Granted"
        case -1744: finderTitle = "Allow Finder Automation…"
        case -1743: finderTitle = "Finder Automation settings…"
        default: finderTitle = "Finder Automation…"
        }
        let finderItem = NSMenuItem(title: finderTitle, action: #selector(requestFinderAutomation), keyEquivalent: "")
        finderItem.target = self
        finderItem.isEnabled = finderAutomationStatus != 0 && !finderAutomationRequesting && !independentHIDMode
        permissionMenu.addItem(finderItem)
        if tap.enabled && !tap.isRunning {
            permissionMenu.addItem(retry)
        }
        if !ax || !listen || !post {
            let hint = NSMenuItem(title: "If already enabled, remove and re-add Maccer", action: nil, keyEquivalent: "")
            hint.isEnabled = false
            permissionMenu.addItem(hint)
        }
    }

    @objc private func toggleExternalMode() {
        guard !independentHIDMode else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            if self.externalMode {
                alert.messageText = "Return to the native Maccer backend?"
                alert.informativeText = "Disable overlapping Karabiner or other external remaps first. Maccer does not change external profiles. Returning to native mode restores Maccer's own remapping preference."
                alert.addButton(withTitle: "External remaps disabled — return")
            } else {
                alert.messageText = "Use an existing hardware remapper?"
                alert.informativeText = "Maccer will stop its event tap completely, including after restart, to avoid duplicate remaps. Use your existing Karabiner profile for hardware-level remapping. Maccer rule edits will not automatically change that profile; export rules to review in Karabiner. No new driver or service is installed. The external remapper remains independent when Maccer quits."
                alert.addButton(withTitle: "Stop Maccer and use external remapper")
            }
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            let next = !self.externalMode
            if next { self.tap.stop() }
            self.defaults.set(next, forKey: "externalHIDMode")
            self.checkPermissions()
        }
    }

    /// The root-only driver service requires user-authorized execution. The
    /// app never elevates itself or installs a privileged background agent.
    /// The bounded helper and native tap share a backend interlock.
    @objc private func toggleIndependentHID() {
        guard !finderAutomationRequesting else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.independentHIDMode {
                let lease = HIDBackendLock()
                self.revokeHIDSession()
                guard lease.acquire() else {
                    // The running helper sees the revoked session and exits.
                    // The existing recovery timer waits for ownership release.
                    return
                }
                lease.release()
                self.endIndependentPreview()
                return
            }
            guard !self.defaults.bool(forKey: "externalHIDMode"), !self.updater.isBusy else { return }
            let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/MaccerHIDPilot")
            guard FileManager.default.isExecutableFile(atPath: helper.path) else {
                self.showHIDNotice("HID preview is not bundled", "This build has no independent HID helper. Native remapping is unchanged.")
                return
            }
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                let pipe = Pipe()
                process.executableURL = helper
                process.arguments = ["--list"]
                process.standardOutput = pipe
                process.standardError = FileHandle.nullDevice
                do {
                    try process.run()
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()
                    guard process.terminationStatus == 0 else { throw RuleError.invalid("Device enumeration failed") }
                    let choices = String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { row -> (UInt64, String)? in
                        let parts = row.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
                        guard parts.count == 2, let id = UInt64(parts[0]), id != 0 else { return nil }
                        return (id, String(parts[1]).trimmingCharacters(in: .whitespaces))
                    }
                    DispatchQueue.main.async { [weak self] in self?.chooseHIDDevice(choices, helper: helper) }
                } catch {
                    DispatchQueue.main.async { [weak self] in self?.showHIDNotice("Could not list USB keyboards", "Native remapping is unchanged.") }
                }
            }
        }
    }

    private func beginPreviewRecovery(window: TimeInterval = 120) {
        previewTimer?.invalidate()
        previewRecovery = HIDPreviewRecovery(now: ProcessInfo.processInfo.systemUptime, authorizationWindow: window)
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.reconcilePreview() }
        previewTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        reconcilePreview()
    }

    private func reconcilePreview() {
        guard independentHIDMode, var recovery = previewRecovery else {
            previewTimer?.invalidate(); previewTimer = nil
            return
        }
        if sessionPermit != nil && (!sessionActive || sleeping || !NativeSafetyProbe.readiness().authorized ||
                                     NativeSafetyProbe.secureInputActiveOrUnknown()) {
            revokeHIDSession()
        }
        let lease = HIDBackendLock()
        let available = lease.acquire()
        lease.release()
        let restore = recovery.shouldRestoreNative(leaseAvailable: available, now: ProcessInfo.processInfo.systemUptime,
                                                   attempted: sessionPermit?.wasClaimed == true,
                                                   authorizationEnded: sessionPermit == nil || sessionPermit?.isRevoked == true)
        previewRecovery = recovery
        if restore { endIndependentPreview() }
    }

    private func revokeHIDSession() {
        actionBroker?.revoke()
        actionBroker = nil
        sessionPermit?.revoke()
        sessionPermit = nil
    }

    private func endIndependentPreview() {
        previewTimer?.invalidate(); previewTimer = nil
        previewRecovery = nil
        revokeHIDSession()
        defaults.set(false, forKey: "independentHIDPreview")
        tap.clearInterruption()
        checkPermissions()
    }

    private func showHIDNotice(_ title: String, _ detail: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.runModal()
    }

    private func chooseHIDDevice(_ devices: [(UInt64, String)], helper: URL) {
        guard !externalMode, !updater.isBusy else { return }
        guard !devices.isEmpty else {
            showHIDNotice("No eligible USB keyboards", "No supported external USB keyboard or pointer interfaces were found. Native remapping is unchanged.")
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Independent HID — supervised preview"
        alert.informativeText = "Select up to four supported external USB keyboard/pointer interfaces, including at least one keyboard. Leave separate working keyboard and pointer recovery inputs unselected. Stop Karabiner Core-Service first. The preview lasts at most 15 seconds. Supported configured application and shell actions run only in your normal Maccer user session; Permanent Finder deletion is unavailable because macOS cannot atomically verify identity during removal. Maccer copies an administrator command but will not run it. Native remapping resumes when the helper exits or the authorization window expires."
        let choices = NSStackView()
        choices.orientation = .vertical
        choices.alignment = .leading
        let buttons = devices.map { id, name in NSButton(checkboxWithTitle: "\(name) — \(id)", target: nil, action: nil) }
        buttons.forEach { choices.addArrangedSubview($0) }
        alert.accessoryView = choices
        alert.addButton(withTitle: "Pause native & copy command")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let selected = zip(devices, buttons).filter { $0.1.state == .on }.map { $0.0.0 }
        guard (1...4).contains(selected.count), !updater.isBusy, !externalMode else { return }
        let file = HIDBackendLock.openFile()
        guard file >= 0 else {
            showHIDNotice("Could not prepare backend interlock", "Native remapping is unchanged.")
            return
        }
        close(file)
        let rules = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Maccer/rules.json")
        guard FileManager.default.fileExists(atPath: rules.path) else {
            showHIDNotice("No saved rule file", "Save your Maccer rules before using the preview.")
            return
        }
        func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        guard let permit = try? HIDSessionPermit(registryIDs: selected, rulesURL: rules, scope: tap.scope) else {
            showHIDNotice("Could not authorize a hardware session", "Native remapping is unchanged.")
            return
        }
        guard let broker = try? HIDUserActionBroker(permit: permit) else {
            permit.revoke()
            showHIDNotice("Could not prepare user-session actions", "Native remapping is unchanged.")
            return
        }
        sessionPermit = permit
        actionBroker = broker
        defaults.set(true, forKey: "independentHIDPreview")
        tap.stop()
        checkPermissions()
        beginPreviewRecovery()
        let command = "/usr/bin/sudo " + quote(helper.path) + " --pilot " + selected.map(String.init).joined(separator: ",") + " " + quote(rules.path) + " " + quote(permit.token) + " " + quote(permit.scopeData.base64EncodedString())
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command, forType: .string)
        showHIDNotice("Preview command copied", "Paste the command in Terminal and approve it yourself within two minutes. Do not test with real credentials. Native remapping will recover automatically after the helper exits, or if no helper starts. You can also end the preview in the menu.")
    }

    @objc private func exportKarabiner() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            NSApp.activate(ignoringOtherApps: true)
            do {
                let result = try KarabinerExporter.encode(self.ruleStore.rules, scope: self.tap.scope)
                let review = NSAlert()
                review.messageText = "Export rules for external hardware remapping?"
                review.informativeText = "This creates a Karabiner complex-modifications JSON asset. Review and import it in Karabiner yourself; it does not modify or activate any existing profile. Shell actions are included as configured. Backend behavior can differ."
                if !result.omitted.isEmpty {
                    review.informativeText += "\n\nOmitted for safety or incompatibility (\(result.omitted.count)):\n" + result.omitted.joined(separator: "\n")
                }
                review.addButton(withTitle: "Save JSON")
                review.addButton(withTitle: "Cancel")
                guard review.runModal() == .alertFirstButtonReturn else { return }
                let panel = NSSavePanel()
                panel.title = "Export Karabiner rules"
                panel.nameFieldStringValue = "maccer-hardware.json"
                panel.allowedContentTypes = [.json]
                guard panel.runModal() == .OK, let url = panel.url else { return }
                try result.data.write(to: url, options: .atomic)
            } catch {
                let alert = NSAlert(error: error)
                alert.runModal()
            }
        }
    }

    @objc private func toggleEnabled() {
        guard !externalMode else { return }
        tap.enabled.toggle()
        if tap.enabled { tap.clearInterruption() }
        defaults.set(tap.enabled, forKey: "enabled")
        checkPermissions()
    }

    private func updateScope() {
        if independentHIDMode { revokeHIDSession() }
        tap.scope = ApplicationScope(
            systemWide: defaults.bool(forKey: "systemWide"),
            identifiers: Set(selectedApps.keys)
        )
    }

    private func rebuildScopeMenu() {
        scopeMenu.removeAllItems()
        let all = NSMenuItem(title: "System-wide", action: #selector(selectSystemWide), keyEquivalent: "")
        all.target = self
        all.state = tap.scope.systemWide ? .on : .off
        scopeMenu.addItem(all)
        let selected = NSMenuItem(title: "Selected applications only", action: #selector(selectSpecificApps), keyEquivalent: "")
        selected.target = self
        selected.state = tap.scope.systemWide ? .off : .on
        scopeMenu.addItem(selected)
        scopeMenu.addItem(.separator())
        add("Add applications…", #selector(addApplications), to: scopeMenu)

        if selectedApps.isEmpty {
            let empty = NSMenuItem(title: "No applications selected", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            scopeMenu.addItem(empty)
        } else {
            let remove = NSMenuItem(title: "Remove application", action: nil, keyEquivalent: "")
            let submenu = NSMenu(title: "Remove application")
            submenu.autoenablesItems = false
            for (id, name) in selectedApps.sorted(by: { ($0.value.lowercased(), $0.key) < ($1.value.lowercased(), $1.key) }) {
                let item = NSMenuItem(title: "\(name) — \(id)", action: #selector(removeApplication(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = id
                submenu.addItem(item)
            }
            remove.submenu = submenu
            scopeMenu.addItem(remove)
        }
    }

    @objc private func selectSystemWide() {
        defaults.set(true, forKey: "systemWide")
        updateScope()
        refreshMenu()
    }

    @objc private func selectSpecificApps() {
        defaults.set(false, forKey: "systemWide")
        updateScope()
        refreshMenu()
    }

    @objc private func addApplications() {
        // Defer presentation until the status menu has finished tracking.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let panel = NSOpenPanel()
            panel.title = "Choose applications for Maccer"
            panel.prompt = "Add"
            panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
            panel.allowedContentTypes = [.applicationBundle]
            panel.canChooseFiles = true
            panel.canChooseDirectories = false
            panel.allowsMultipleSelection = true
            panel.treatsFilePackagesAsDirectories = false
            NSApp.activate(ignoringOtherApps: true)
            guard panel.runModal() == .OK else { return }

            var invalid = false
            for url in panel.urls {
                guard let bundle = Bundle(url: url),
                      let id = bundle.bundleIdentifier, !id.isEmpty else {
                    invalid = true
                    continue
                }
                let name = FileManager.default.displayName(atPath: url.path)
                self.selectedApps[id] = name
            }
            self.saveApplications()
            if invalid {
                let alert = NSAlert()
                alert.messageText = "Some applications could not be added"
                alert.informativeText = "Maccer needs an application bundle with a valid bundle identifier."
                alert.runModal()
            }
        }
    }

    @objc private func removeApplication(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        selectedApps.removeValue(forKey: id)
        saveApplications()
    }

    private func saveApplications() {
        defaults.set(selectedApps, forKey: "selectedApps")
        updateScope()
        refreshMenu()
    }

    @objc private func requestPermission() {
        openPermissionPane("Privacy_Accessibility")
    }

    @objc private func requestInputPermission() {
        openPermissionPane("Privacy_ListenEvent")
    }

    private func openPermissionPane(_ pane: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
                NSWorkspace.shared.open(url)
            }
            self.checkPermissions()
        }
    }

    @objc private func retryTap() {
        guard !externalMode && tap.enabled else { return }
        tap.clearInterruption()
        checkPermissions()
    }

    @objc private func showSettings() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.settingsWindow == nil {
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 840, height: 570), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
                window.title = "Maccer Settings"
                window.contentViewController = NSHostingController(rootView: SettingsView(store: self.ruleStore))
                window.subtitle = "Closing this window keeps Maccer running in the menu bar"
                window.isReleasedWhenClosed = false
                window.center()
                self.settingsWindow = window
            }
            NSApp.activate(ignoringOtherApps: true)
            self.settingsWindow?.makeKeyAndOrderFront(nil)
        }
    }

    private func refreshLoginState() {
        DispatchQueue.global(qos: .utility).async {
            let state = SMAppService.mainApp.status
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.loginState = state
                self.refreshMenu()
            }
        }
    }

    @objc private func openLoginSettings() { SMAppService.openSystemSettingsLoginItems() }

    @objc private func toggleLogin() {
        let service = SMAppService.mainApp
        if fallbackLoginEnabled || service.status == .enabled || service.status == .requiresApproval {
            do {
                if service.status == .enabled || service.status == .requiresApproval {
                    try service.unregister()
                }
                if fallbackLoginEnabled {
                    try FileManager.default.removeItem(at: loginAgent)
                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
                    process.arguments = ["bootout", "gui/\(getuid())/com.websterwh.maccer.login"]
                    process.standardOutput = FileHandle.nullDevice
                    process.standardError = FileHandle.nullDevice
                    try? process.run()
                }
            } catch { showLoginError(error) }
        } else {
            do {
                try service.register()
                if service.status == .requiresApproval { openLoginSettings() }
                if service.status == .notFound || service.status == .notRegistered {
                    throw RuleError.invalid("The native login service did not register.")
                }
            } catch {
                // Some ad-hoc signed builds are not recognized by SMAppService.
                // Offer a transparent per-user login agent, never install silently.
                let alert = NSAlert()
                alert.messageText = "Native login item unavailable"
                alert.informativeText = error.localizedDescription + "\n\nMaccer can instead create a per-user LaunchAgent that opens this copy at your next login. Install Maccer.app in a permanent location (preferably /Applications) first."
                alert.addButton(withTitle: "Use LaunchAgent")
                alert.addButton(withTitle: "Cancel")
                if alert.runModal() == .alertFirstButtonReturn {
                    do {
                        if service.status == .enabled || service.status == .requiresApproval { try service.unregister() }
                        let path = Bundle.main.bundlePath
                        guard path.hasSuffix(".app"), !path.contains("/AppTranslocation/"), !path.hasPrefix("/Volumes/") else {
                            throw RuleError.invalid("Move Maccer.app into Applications and launch that copy first.")
                        }
                        let agent: [String: Any] = [
                            "Label": "com.websterwh.maccer.login",
                            "ProgramArguments": ["/usr/bin/open", "-a", path],
                            "RunAtLoad": true,
                            "LimitLoadToSessionType": "Aqua"
                        ]
                        try FileManager.default.createDirectory(at: loginAgent.deletingLastPathComponent(), withIntermediateDirectories: true)
                        let data = try PropertyListSerialization.data(fromPropertyList: agent, format: .xml, options: 0)
                        try data.write(to: loginAgent, options: .atomic)
                    } catch { showLoginError(error) }
                }
            }
        }
        refreshLoginState()
        refreshMenu()
    }

    private func showLoginError(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = "Could not change launch at login"
        alert.informativeText = error.localizedDescription
        alert.runModal()
    }

    @objc private func quit() { tap.enabled = false; tap.stop(); NSApplication.shared.terminate(nil) }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.setActivationPolicy(.accessory)
app.delegate = delegate
app.run()
