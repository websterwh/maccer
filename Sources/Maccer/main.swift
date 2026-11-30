import AppKit
import ApplicationServices
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let tap = EventTap()
    private let defaults = UserDefaults.standard
    private var statusItem: NSStatusItem!
    private let status = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let enabled = NSMenuItem(title: "Enable Control-click remapping", action: #selector(toggleEnabled), keyEquivalent: "")
    private let browser = NSMenuItem(title: "Browsers only", action: #selector(toggleScope), keyEquivalent: "")
    private let login = NSMenuItem(title: "Launch at login", action: #selector(toggleLogin), keyEquivalent: "")

    func applicationDidFinishLaunching(_ notification: Notification) {
        defaults.register(defaults: ["enabled": true, "browsersOnly": true])
        tap.enabled = defaults.bool(forKey: "enabled")
        tap.browsersOnly = defaults.bool(forKey: "browsersOnly")
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "cursorarrow.click", accessibilityDescription: "Maccer")
        statusItem.button?.image?.isTemplate = true

        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        status.isEnabled = false
        menu.addItem(status)
        menu.addItem(.separator())
        for item in [enabled, browser, login] {
            item.target = self
            menu.addItem(item)
        }
        menu.addItem(.separator())
        add("Request Accessibility Permission", #selector(requestPermission), to: menu)
        add("Retry Event Tap", #selector(retryTap), to: menu)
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
            status.title = tap.enabled ? "Control-click → Command-click" : "Remapping paused"
        }
        enabled.state = tap.enabled ? .on : .off
        browser.state = tap.browsersOnly ? .on : .off
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        login.isEnabled = SMAppService.mainApp.status != .notFound
        statusItem.button?.toolTip = "Maccer: " + status.title
    }

    @objc private func toggleEnabled() {
        tap.enabled.toggle()
        defaults.set(tap.enabled, forKey: "enabled")
        refreshMenu()
    }

    @objc private func toggleScope() {
        tap.browsersOnly.toggle()
        defaults.set(tap.browsersOnly, forKey: "browsersOnly")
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

    @objc private func toggleLogin() {
        do {
            let service = SMAppService.mainApp
            if service.status == .enabled || service.status == .requiresApproval {
                try service.unregister()
            } else {
                try service.register()
                if service.status == .requiresApproval {
                    SMAppService.openSystemSettingsLoginItems()
                }
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = "Could not change launch at login"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
        refreshMenu()
    }

    @objc private func quit() { NSApplication.shared.terminate(nil) }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.setActivationPolicy(.accessory)
app.delegate = delegate
app.run()
