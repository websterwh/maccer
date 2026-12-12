import AppKit
import ApplicationServices
import Carbon
import Foundation
import MaccerCore

/// Read-only authority for the currently focused Finder file view. A
/// selection is never supplied by the root helper, clipboard, a shell, or
/// a previously cached Finder window.
public enum FinderSelectionAuthority {
    public struct Snapshot {
        public let processID: pid_t
        public let role: String
        public let urls: [URL]
        fileprivate let focused: AXUIElement
        fileprivate let container: AXUIElement
        fileprivate let elements: [AXUIElement]

        public func matches(_ other: Snapshot) -> Bool {
            processID == other.processID && role == other.role &&
                CFEqual(focused, other.focused) && CFEqual(container, other.container) &&
                elements.count == other.elements.count &&
                elements.allSatisfy { item in other.elements.contains { CFEqual(item, $0) } } &&
                Set(urls.map(\.path)) == Set(other.urls.map(\.path))
        }
    }

    private static let contentRoles: Set<String> = ["AXList", "AXOutline", "AXTable", "AXGrid", "AXBrowser", "AXGroup", "AXScrollArea", "AXLayoutArea"]
    private static let disallowedRoles: Set<String> = ["AXToolbar", "AXSheet", "AXDialog", "AXMenu", "AXMenuBar", "AXButton", "AXPopUpButton", "AXSearchField", "AXComboBox", "AXSecureTextField", "AXUnknown"]

    private static func value(_ element: AXUIElement, _ name: String, deadline: TimeInterval) -> CFTypeRef? {
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        guard remaining > 0, remaining.isFinite else { return nil }
        AXUIElementSetMessagingTimeout(element, Float(min(0.012, remaining)))
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success else { return nil }
        return result
    }

    private static func element(_ raw: CFTypeRef?) -> AXUIElement? {
        guard let raw, CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        return unsafeBitCast(raw, to: AXUIElement.self)
    }

    private static func currentFinder(_ pid: pid_t) -> Bool {
        guard pid > 0, let app = NSWorkspace.shared.frontmostApplication else { return false }
        return app.processIdentifier == pid && app.bundleIdentifier == "com.apple.finder" &&
            app.bundleURL?.path == "/System/Library/CoreServices/Finder.app"
    }

    private static func role(_ item: AXUIElement, deadline: TimeInterval) -> String? {
        guard let name = value(item, kAXRoleAttribute as String, deadline: deadline) as? String,
              HIDUserActionPolicy.validFocusRole(name), !name.hasPrefix("AXText"),
              !disallowedRoles.contains(name) else { return nil }
        var writable: DarwinBoolean = false
        let status = AXUIElementIsAttributeSettable(item, kAXSelectedTextAttribute as CFString, &writable)
        guard status == .success || status == .attributeUnsupported || status == .noValue,
              !writable.boolValue else { return nil }
        return name
    }

    /// Finder's dictionary identifies 'sele' (front-window selection) and
    /// 'pURL' (item URL). Use a read-only get event to the exact running PID;
    /// never ask macOS to grant Automation permission or launch an app.
    private static func finderURLs(pid: pid_t, deadline: TimeInterval) -> [URL]? {
        let target = NSAppleEventDescriptor(processIdentifier: pid)
        guard let desc = target.aeDesc, currentFinder(pid),
              ProcessInfo.processInfo.systemUptime < deadline,
              AEDeterminePermissionToAutomateTarget(desc, AEEventClass(kAECoreSuite), AEEventID(kAEGetData), false) == noErr
        else { return nil }
        func property(_ code: OSType, of container: NSAppleEventDescriptor) -> NSAppleEventDescriptor? {
            let spec = NSAppleEventDescriptor.record()
            spec.setDescriptor(NSAppleEventDescriptor(typeCode: OSType(cProperty)), forKeyword: AEKeyword(keyAEDesiredClass))
            spec.setDescriptor(NSAppleEventDescriptor(enumCode: OSType(formPropertyID)), forKeyword: AEKeyword(keyAEKeyForm))
            spec.setDescriptor(NSAppleEventDescriptor(typeCode: code), forKeyword: AEKeyword(keyAEKeyData))
            spec.setDescriptor(container, forKeyword: AEKeyword(keyAEContainer))
            return spec.coerce(toDescriptorType: DescType(typeObjectSpecifier))
        }
        // get URL of selection, not a script that resolves an alias and
        // flattens names into newline-delimited command arguments.
        guard let selection = property(0x73656c65, of: NSAppleEventDescriptor.null()),
              let urlSpec = property(0x7055524c, of: selection) else { return nil }
        let event = NSAppleEventDescriptor(eventClass: AEEventClass(kAECoreSuite), eventID: AEEventID(kAEGetData),
                                           targetDescriptor: target, returnID: AEReturnID(kAutoGenerateReturnID),
                                           transactionID: AETransactionID(kAnyTransactionID))
        event.setParam(urlSpec, forKeyword: AEKeyword(keyDirectObject))
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        guard remaining > 0,
              let reply = try? event.sendEvent(options: [.waitForReply, .neverInteract, .dontRecord], timeout: min(remaining, 0.04)),
              reply.paramDescriptor(forKeyword: AEKeyword(keyErrorNumber))?.int32Value ?? 0 == 0,
              let data = reply.paramDescriptor(forKeyword: AEKeyword(keyDirectObject)),
              data.descriptorType == DescType(typeAEList), (1...64).contains(data.numberOfItems) else { return nil }
        var urls: [URL] = []
        for index in 1...data.numberOfItems {
            guard let item = data.atIndex(index), let string = item.stringValue,
                  let url = URL(string: string), url.isFileURL else { return nil }
            urls.append(url)
        }
        return urls
    }

    /// Require two agreeing sources: exact URLs of the focused AX file
    /// view's selected elements, and Finder's own read-only selection.
    /// A matching count alone cannot distinguish a sidebar selection from
    /// the file view. Unknown AX URLs or Automation consent fail closed.
    public static func capture(processID: pid_t, deadline: TimeInterval) -> Snapshot? {
        guard getuid() != 0, geteuid() == getuid(), AXIsProcessTrusted(),
              currentFinder(processID) else { return nil }
        let app = AXUIElementCreateApplication(processID)
        guard let focus = element(value(app, kAXFocusedUIElementAttribute as String, deadline: deadline)),
              let focusRole = role(focus, deadline: deadline) else { return nil }
        var current = focus
        for _ in 0..<7 {
            guard let currentRole = value(current, kAXRoleAttribute as String, deadline: deadline) as? String,
                  !disallowedRoles.contains(currentRole), !currentRole.hasPrefix("AXText") else { return nil }
            if contentRoles.contains(currentRole) {
                let rows = value(current, kAXSelectedRowsAttribute as String, deadline: deadline) as? [AXUIElement]
                let children = value(current, kAXSelectedChildrenAttribute as String, deadline: deadline) as? [AXUIElement]
                if let selected = [rows, children].compactMap({ $0 }).first(where: { !$0.isEmpty }) {
                    guard (1...64).contains(selected.count) else { return nil }
                    // Reject contradictory selection APIs rather than
                    // silently choosing one when they describe different sets.
                    if let rows, let children, !rows.isEmpty, !children.isEmpty, rows.count != children.count { return nil }
                    let exposed = selected.compactMap { item -> URL? in
                        let raw = value(item, kAXURLAttribute as String, deadline: deadline)
                        if let url = raw as? URL, url.isFileURL { return url }
                        if let string = raw as? String, let url = URL(string: string), url.isFileURL { return url }
                        return nil
                    }
                    guard exposed.count == selected.count,
                          let urls = finderURLs(pid: processID, deadline: deadline), urls.count == selected.count,
                          Set(urls.map(\.path)).count == urls.count,
                          Set(exposed.map(\.path)) == Set(urls.map(\.path)),
                          currentFinder(processID),
                          let stillFocused = element(value(app, kAXFocusedUIElementAttribute as String, deadline: deadline)),
                          CFEqual(focus, stillFocused), ProcessInfo.processInfo.systemUptime < deadline else { return nil }
                    return Snapshot(processID: processID, role: focusRole, urls: urls,
                                    focused: focus, container: current, elements: selected)
                }
            }
            if currentRole == "AXWindow" || currentRole == "AXApplication" { break }
            guard let parent = element(value(current, kAXParentAttribute as String, deadline: deadline)),
                  !CFEqual(current, parent) else { break }
            current = parent
        }
        return nil
    }
}
