import AppKit
import ApplicationServices
import CoreGraphics
import ServiceManagement
import UniformTypeIdentifiers
import MaccerCore
import SwiftUI
import Darwin

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let tap = EventTap()
    private let updater = ReleaseUpdater()
    private var selfTestRunning = false
    private var instanceLock: Int32 = -1
    private let diagnosticToggle = NSMenuItem(title: "Start diagnostics…", action: #selector(toggleDiagnostics), keyEquivalent: "")
    private let diagnosticExport = NSMenuItem(title: "Review / export report…", action: #selector(exportDiagnostics), keyEquivalent: "")
    private let diagnosticClear = NSMenuItem(title: "Discard report", action: #selector(clearDiagnostics), keyEquivalent: "")
    private let ruleStore = RuleStore()
    private var settingsWindow: NSWindow?
    private var permissionRetry: Timer?
    private var lastPermissionState = ""
    private var permissionAttempts = 0
    private let inputPermission = NSMenuItem(title: "Grant Input Monitoring…", action: #selector(requestInputPermission), keyEquivalent: "")
    private let postPermission = NSMenuItem(title: "Request event posting access…", action: #selector(requestPostPermission), keyEquivalent: "")
    private let permissionHelp = NSMenuItem(title: "Permission status…", action: #selector(showPermissionHelp), keyEquivalent: "")
    private let permission = NSMenuItem(title: "Request Accessibility Permission", action: #selector(requestPermission), keyEquivalent: "")
    private let retry = NSMenuItem(title: "Retry Event Tap", action: #selector(retryTap), keyEquivalent: "")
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
        defaults.register(defaults: ["enabled": true, "systemWide": false, "automaticUpdateChecks": true])
        tap.enabled = defaults.bool(forKey: "enabled")
        tap.rules = ruleStore.rules
        ruleStore.onChange = { [weak self] rules in self?.tap.rules = rules; self?.refreshMenu() }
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
        scopeMenu.autoenablesItems = false
        scopeItem.submenu = scopeMenu
        menu.addItem(scopeItem)
        login.target = self
        menu.addItem(login)
        loginSettings.target = self
        menu.addItem(loginSettings)
        menu.addItem(.separator())
        add("Settings…", #selector(showSettings), to: menu, key: ",")
        permission.target = self
        retry.target = self
        menu.addItem(permission)
        inputPermission.target = self
        permissionHelp.target = self
        postPermission.target = self
        menu.addItem(inputPermission)
        menu.addItem(postPermission)
        menu.addItem(permissionHelp)
        menu.addItem(retry)
        let diagnosticItem = NSMenuItem(title: "Diagnostics", action: nil, keyEquivalent: "")
        let diagnosticMenu = NSMenu(title: "Diagnostics")
        diagnosticMenu.autoenablesItems = false
        for item in [diagnosticToggle, diagnosticExport, diagnosticClear] {
            item.target = self
            diagnosticMenu.addItem(item)
        }
        diagnosticMenu.addItem(.separator())
        add("Run automatic self-test…", #selector(runSelfTest), to: diagnosticMenu)
        add("Trace Kitty shortcuts…", #selector(traceKitty), to: diagnosticMenu)
        diagnosticItem.submenu = diagnosticMenu
        menu.addItem(diagnosticItem)
        let updatesItem = NSMenuItem(title: "Updates", action: nil, keyEquivalent: "")
        let updatesMenu = NSMenu(title: "Updates")
        updatesMenu.autoenablesItems = false
        add("Check for updates…", #selector(checkUpdates), to: updatesMenu)
        let auto = NSMenuItem(title: "Automatically check for updates", action: #selector(toggleUpdates(_:)), keyEquivalent: "")
        auto.target = self
        auto.state = defaults.bool(forKey: "automaticUpdateChecks") ? .on : .off
        updatesMenu.addItem(auto)
        updatesItem.submenu = updatesMenu
        menu.addItem(updatesItem)
        updater.configure(automatic: defaults.bool(forKey: "automaticUpdateChecks"))
        tap.diagnostics.onChange = { [weak self] in self?.refreshMenu() }
        menu.addItem(.separator())
        add("Quit Maccer", #selector(quit), to: menu, key: "q")
        statusItem.menu = menu

        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(workspaceActivated(_:)), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(workspaceActivated(_:)), name: NSWorkspace.didWakeNotification, object: nil)
        checkPermissions()
        if !AXIsProcessTrusted() && !tap.isRunning { requestPermission() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        permissionRetry?.invalidate()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        tap.stop()
        if instanceLock >= 0 { close(instanceLock); instanceLock = -1 }
    }

    @objc private func traceKitty() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.checkPermissions()
            guard self.tap.isRunning else { self.showPermissionHelp(); return }
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "Trace Kitty shortcuts for 25 seconds?"
            alert.informativeText = "Switch to a disposable Kitty session and try the failing shortcuts. Ctrl+D may close the session, and Ctrl+C interrupts a running command. Avoid typing passwords or private text. Only selected key codes and flags in Kitty, and secure keyboard input status, are recorded."
            alert.addButton(withTitle: "Start trace")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            self.tap.startKittyTrace { report in
                NSApp.activate(ignoringOtherApps: true)
                Diagnostics.previewAndSave(report: report, title: "Kitty shortcut trace", filename: "Maccer-kitty-trace.txt")
            }
        }
    }

    @objc private func runSelfTest() {
        guard !selfTestRunning else { return }
        selfTestRunning = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            NSApp.activate(ignoringOtherApps: true)
            self.tap.runLiveProbe { [weak self] probe in
                guard let self else { return }
                let report = self.tap.selfTestReport(liveProbe: probe)
                self.selfTestRunning = false
                Diagnostics.previewAndSave(report: report, title: "Automatic self-test results", filename: "Maccer-self-test.txt")
            }
        }
    }

    @objc private func checkUpdates() { updater.check(manual: true) }
    @objc private func toggleUpdates(_ sender: NSMenuItem) {
        let value = !defaults.bool(forKey: "automaticUpdateChecks")
        defaults.set(value, forKey: "automaticUpdateChecks")
        sender.state = value ? .on : .off
        updater.configure(automatic: value)
    }

    private func add(_ title: String, _ action: Selector, to menu: NSMenu, key: String = "") {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        menu.addItem(item)
    }

    func menuWillOpen(_ menu: NSMenu) { checkPermissions() }

    @objc private func workspaceActivated(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in self?.checkPermissions() }
    }

    private func checkPermissions() {
        guard statusItem != nil else { return }
        let ax = AXIsProcessTrusted()
        let listen = CGPreflightListenEventAccess()
        let post = CGPreflightPostEventAccess()
        if !ax && tap.isRunning { tap.stop() }
        if ax && !tap.isRunning { _ = tap.start() }
        let state = "AX=\(ax) listen=\(listen) post=\(post) tap=\(tap.isRunning)"
        if state != lastPermissionState {
            tap.diagnostics.log("permission status: \(state)")
            lastPermissionState = state
        }
        refreshMenu()
        if tap.isRunning {
            permissionRetry?.invalidate(); permissionRetry = nil
            permissionAttempts = 0
        } else if permissionRetry == nil && permissionAttempts < 60 {
            let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
                guard let self else { return }
                self.permissionAttempts += 1
                self.checkPermissions()
                if self.permissionAttempts >= 60 {
                    self.permissionRetry?.invalidate(); self.permissionRetry = nil
                }
            }
            permissionRetry = timer
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    private func refreshMenu() {
        let ax = AXIsProcessTrusted()
        let listen = CGPreflightListenEventAccess()
        let post = CGPreflightPostEventAccess()
        if !tap.isRunning {
            status.title = !ax ? "Accessibility permission required" : !listen ? "Input Monitoring permission required" : !post ? "Event posting permission required" : "Event tap unavailable — retry"
        } else {
            if !post {
                status.title = "Event posting permission required"
            } else if !tap.enabled {
                status.title = "Remapping paused"
            } else if !tap.scope.systemWide && selectedApps.isEmpty && !ruleStore.rules.contains(where: \.enabled) {
                status.title = "Choose applications to enable remapping"
            } else {
                status.title = "Remapping active"
            }
        }
        enabled.title = tap.enabled ? "Pause remapping" : "Resume remapping"
        enabled.state = .off
        scopeItem.title = tap.scope.systemWide ? "Ctrl-click scope: System-wide" : "Ctrl-click scope: Selected apps (\(selectedApps.count))"
        rebuildScopeMenu()
        permission.isHidden = ax
        inputPermission.isHidden = listen
        postPermission.isHidden = post
        permissionHelp.isHidden = false
        retry.isHidden = tap.isRunning
        let nativeStatus = SMAppService.mainApp.status
        login.state = fallbackLoginEnabled || nativeStatus == .enabled ? .on : (nativeStatus == .requiresApproval ? .mixed : .off)
        login.title = fallbackLoginEnabled ? "Launch at login (LaunchAgent)" : "Launch at login"
        login.isEnabled = true
        loginSettings.isHidden = nativeStatus != .requiresApproval
        diagnosticToggle.title = tap.diagnostics.active ? "Stop diagnostics" : "Start diagnostics…"
        diagnosticExport.isEnabled = tap.diagnostics.hasSession
        diagnosticClear.isEnabled = tap.diagnostics.hasSession
        let needsAttention = !tap.isRunning || !ax || !post || !listen
        let symbol = tap.diagnostics.active ? "record.circle" : needsAttention ? "exclamationmark.triangle" : "cursorarrow.click"
        statusItem.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tap.diagnostics.active ? "Maccer diagnostics recording" : "Maccer: " + status.title)
        statusItem.button?.image?.isTemplate = true
        statusItem.button?.toolTip = tap.diagnostics.active ? "Maccer: diagnostics recording (2 min maximum)" : "Maccer: " + status.title
    }

    @objc private func toggleDiagnostics() {
        if tap.diagnostics.active { tap.diagnostics.stop(); return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let alert = NSAlert()
            alert.messageText = "Start temporary diagnostics?"
            alert.informativeText = "Records shortcut codes, modifiers, app IDs and rule decisions for up to two minutes in memory. Avoid typing passwords or private text while testing. Unmodified keys not used by rules are omitted by default. Nothing is uploaded. Starting replaces the previous report."
            let full = NSButton(checkboxWithTitle: "Include all key codes (for missing key troubleshooting)", target: nil, action: nil)
            full.frame = NSRect(x: 0, y: 0, width: 390, height: 24)
            alert.accessoryView = full
            alert.addButton(withTitle: "Start")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            let info = Bundle.main.infoDictionary
            let arch: String
            #if arch(arm64)
            arch = "arm64"
            #else
            arch = "x86_64"
            #endif
            let otherRemappers = NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier).filter {
                let id = $0.lowercased()
                return id.contains("karabiner") || id.contains("hammerspoon") || id.contains("bettertouchtool") || id.contains("keyboardmaestro")
            }
            let header = """
            Version: \(info?["CFBundleShortVersionString"] ?? "?") (\(info?["CFBundleVersion"] ?? "?"))
            macOS: \(ProcessInfo.processInfo.operatingSystemVersionString)
            Architecture: \(arch)
            Accessibility: \(AXIsProcessTrusted())
            Input Monitoring: \(CGPreflightListenEventAccess())
            Event posting: \(CGPreflightPostEventAccess())
            Event tap: \(self.tap.isRunning)
            Other visible remappers: \(otherRemappers.isEmpty ? "none detected (background helpers may still run)" : otherRemappers.joined(separator: ", "))
            Remapping enabled: \(self.tap.enabled)
            Rules: \(self.ruleStore.rules.filter(\.enabled).count) enabled / \(self.ruleStore.rules.count)
            Ctrl-click scope: \(self.tap.scope.systemWide ? "system-wide" : "selected apps (\(self.selectedApps.count))")
            Native login status: \(SMAppService.mainApp.status.rawValue)
            LaunchAgent present: \(self.fallbackLoginEnabled)
            """
            self.tap.diagnostics.start(header: header, includeUnmodified: full.state == .on)
        }
    }

    @objc private func exportDiagnostics() {
        DispatchQueue.main.async { [weak self] in self?.tap.diagnostics.previewAndSave() }
    }
    @objc private func clearDiagnostics() { tap.diagnostics.clear() }

    @objc private func toggleEnabled() {
        tap.enabled.toggle()
        tap.diagnostics.log("remapping enabled: \(tap.enabled)")
        defaults.set(tap.enabled, forKey: "enabled")
        refreshMenu()
    }

    private func updateScope() {
        tap.diagnostics.log("Ctrl-click scope changed")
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
        guard !tap.isRunning && !AXIsProcessTrusted() else { checkPermissions(); return }
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") { NSWorkspace.shared.open(url) }
        permissionAttempts = 0
        checkPermissions()
    }

    @objc private func requestInputPermission() {
        guard !CGPreflightListenEventAccess() else { checkPermissions(); return }
        let granted = CGRequestListenEventAccess()
        tap.diagnostics.log("Input Monitoring request returned \(granted)")
        permissionAttempts = 0
        checkPermissions()
        if !CGPreflightListenEventAccess() {
            // A previously denied or stale authorization may not prompt again.
            // Explain the actual result rather than silently opening Settings.
            DispatchQueue.main.async { [weak self] in self?.presentPermissionStatus(preferInput: true) }
        }
    }

    @objc private func requestPostPermission() {
        guard !CGPreflightPostEventAccess() else { checkPermissions(); return }
        let granted = CGRequestPostEventAccess()
        tap.diagnostics.log("event posting request returned \(granted)")
        if !granted, let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
        checkPermissions()
    }

    @objc private func retryTap() {
        permissionAttempts = 0
        if !AXIsProcessTrusted() { requestPermission(); return }
        if !tap.isRunning { _ = tap.start() }
        checkPermissions()
    }

    @objc private func showPermissionHelp() { presentPermissionStatus(preferInput: false) }

    private func presentPermissionStatus(preferInput: Bool) {
        checkPermissions()
        NSApp.activate(ignoringOtherApps: true)
        let ax = AXIsProcessTrusted()
        let listen = CGPreflightListenEventAccess()
        let post = CGPreflightPostEventAccess()
        let running = tap.isRunning
        let alert = NSAlert()
        alert.messageText = running && ax && listen && post ? "Maccer permissions granted" : "Maccer permission status — attention needed"
        var detail = """
        Accessibility: \(ax ? "Granted" : "Not granted")
        Input Monitoring: \(listen ? "Granted" : "Not granted")
        Event posting: \(post ? "Granted" : "Not granted")
        Keyboard event tap: \(running ? "Running" : "Not running")

        Installed copy: \(Bundle.main.bundlePath)
        """
        if !listen || !ax || !post || !running {
            detail += "\n\nNo macOS prompt does not mean permission was granted. Open the appropriate Privacy & Security pane, verify the entry for this installed copy, and enable it. If an old entry is enabled but access remains denied, remove just that entry and add the installed app again. Quit and reopen Maccer afterward. Maccer cannot authorize itself."
        }
        alert.informativeText = detail
        let inputFirst = preferInput || (ax && !listen)
        alert.addButton(withTitle: inputFirst ? "Input Monitoring Settings" : "Accessibility Settings")
        alert.addButton(withTitle: inputFirst ? "Accessibility Settings" : "Input Monitoring Settings")
        alert.addButton(withTitle: "Close")
        let response = alert.runModal()
        if response == .alertFirstButtonReturn || response == .alertSecondButtonReturn {
            let input = response == .alertFirstButtonReturn ? inputFirst : !inputFirst
            let pane = input ? "Privacy_ListenEvent" : "Privacy_Accessibility"
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
                NSWorkspace.shared.open(url)
            }
        }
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

    @objc private func openLoginSettings() { SMAppService.openSystemSettingsLoginItems() }

    @objc private func toggleLogin() {
        let service = SMAppService.mainApp
        tap.diagnostics.log("login toggle: native=\(service.status.rawValue) fallback=\(fallbackLoginEnabled)")
        defer { tap.diagnostics.log("login result: native=\(service.status.rawValue) fallback=\(fallbackLoginEnabled)") }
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
                let failure = error as NSError
                tap.diagnostics.log("native login registration error \(failure.domain) code=\(failure.code)")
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
        refreshMenu()
    }

    private func showLoginError(_ error: Error) {
        let failure = error as NSError
        tap.diagnostics.log("login error \(failure.domain) code=\(failure.code)")
        let alert = NSAlert()
        alert.messageText = "Could not change launch at login"
        alert.informativeText = error.localizedDescription
        alert.runModal()
    }

    @objc private func quit() { tap.enabled = false; tap.stop(); NSApplication.shared.terminate(nil) }
}

// CI exercises the isolated harness without opening windows or installing a tap.
if CommandLine.arguments.contains("--self-test-ci") {
    let (ok, report) = EventTap().selfTestControls()
    print(report)
    exit(ok ? 0 : 1)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.setActivationPolicy(.accessory)
app.delegate = delegate
app.run()
