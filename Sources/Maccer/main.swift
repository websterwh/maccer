import AppKit
import ApplicationServices
import ServiceManagement
import UniformTypeIdentifiers
import MaccerCore
import SwiftUI
import Darwin

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let tap = EventTap()
    private let ruleStore = RuleStore()
    private var settingsWindow: NSWindow?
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
        defaults.register(defaults: ["enabled": true, "systemWide": false])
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
        menu.addItem(retry)
        menu.addItem(.separator())
        add("Quit Maccer", #selector(quit), to: menu, key: "q")
        statusItem.menu = menu

        if AXIsProcessTrusted() {
            tap.start()
        } else {
            requestPermission()
        }
        refreshMenu()
    }

    func applicationWillTerminate(_ notification: Notification) {
        tap.stop()
    }

    private func add(_ title: String, _ action: Selector, to menu: NSMenu, key: String = "") {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        menu.addItem(item)
    }

    func menuWillOpen(_ menu: NSMenu) {
        if !tap.isRunning && AXIsProcessTrusted() { tap.start() }
        refreshMenu()
    }

    private func refreshMenu() {
        if !AXIsProcessTrusted() {
            status.title = "Accessibility permission required"
        } else if !tap.isRunning {
            status.title = "Event tap unavailable — retry"
        } else {
            if !tap.enabled {
                status.title = "Remapping paused"
            } else if !tap.scope.systemWide && selectedApps.isEmpty && !ruleStore.rules.contains(where: \.enabled) {
                status.title = "Choose applications to enable remapping"
            } else {
                status.title = "Remapping active"
            }
        }
        enabled.state = tap.enabled ? .on : .off
        scopeItem.title = tap.scope.systemWide ? "Ctrl-click scope: System-wide" : "Ctrl-click scope: Selected apps (\(selectedApps.count))"
        rebuildScopeMenu()
        permission.isHidden = AXIsProcessTrusted()
        retry.isHidden = !AXIsProcessTrusted() || tap.isRunning
        let nativeStatus = SMAppService.mainApp.status
        login.state = fallbackLoginEnabled || nativeStatus == .enabled ? .on : (nativeStatus == .requiresApproval ? .mixed : .off)
        login.title = fallbackLoginEnabled ? "Launch at login (LaunchAgent)" : "Launch at login"
        login.isEnabled = true
        loginSettings.isHidden = nativeStatus != .requiresApproval
        statusItem.button?.toolTip = "Maccer: " + status.title
    }

    @objc private func toggleEnabled() {
        tap.enabled.toggle()
        defaults.set(tap.enabled, forKey: "enabled")
        refreshMenu()
    }

    private func updateScope() {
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
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if AXIsProcessTrustedWithOptions(options) { tap.start() }
        refreshMenu()
    }

    @objc private func retryTap() {
        if AXIsProcessTrusted() { tap.start() } else { requestPermission() }
        refreshMenu()
    }

    @objc private func showSettings() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.settingsWindow == nil {
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 840, height: 570), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
                window.title = "Maccer Settings"
                window.contentViewController = NSHostingController(rootView: SettingsView(store: self.ruleStore))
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
        refreshMenu()
    }

    private func showLoginError(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = "Could not change launch at login"
        alert.informativeText = error.localizedDescription
        alert.runModal()
    }

    @objc private func quit() { NSApplication.shared.terminate(nil) }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.setActivationPolicy(.accessory)
app.delegate = delegate
app.run()
