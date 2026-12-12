import AppKit
import ApplicationServices
import Carbon
import Foundation
import MaccerCore

/// Read-only authority for the current Finder file view. An unavailable,
/// ambiguous, or changed selection can never authorize a filesystem action.
public enum FinderSelectionAuthority {
    public struct Snapshot {
        public let processID: pid_t
        public let role: String
        public let urls: [URL]
        fileprivate let focused: AXUIElement
        fileprivate let window: AXUIElement
        fileprivate let container: AXUIElement
        fileprivate let rows: [AXUIElement]?
        fileprivate let children: [AXUIElement]?

        public func matches(_ other: Snapshot) -> Bool {
            processID == other.processID && role == other.role &&
                CFEqual(focused, other.focused) && CFEqual(window, other.window) &&
                CFEqual(container, other.container) &&
                FinderSelectionAuthority.sameElements(rows, other.rows) &&
                FinderSelectionAuthority.sameElements(children, other.children) &&
                FinderSelectionAuthority.sameFileURLs(urls, other.urls)
        }
    }

    private struct AXCapture {
        let focus: AXUIElement
        let window: AXUIElement
        let container: AXUIElement
        let role: String
        let rows: [AXUIElement]?
        let children: [AXUIElement]?
        let urls: [URL]
    }

    private enum SelectionAttribute {
        case unavailable
        case elements([AXUIElement])
        case invalid
    }

    private static let contentRoles: Set<String> = [
        "AXList", "AXOutline", "AXTable", "AXGrid", "AXBrowser",
        "AXGroup", "AXScrollArea", "AXLayoutArea"
    ]
    // Only roles known to describe a Finder content tree. An AX-prefixed
    // string alone is not sufficient evidence of a non-editable file view.
    private static let structuralRoles: Set<String> = contentRoles.union([
        "AXWindow", "AXSplitGroup", "AXRow", "AXCell", "AXColumn",
        "AXImage", "AXStaticText", "AXLink", "AXListItem", "AXIcon", "AXLayoutItem"
    ])
    private static let deniedRoles: Set<String> = [
        "AXToolbar", "AXSheet", "AXDialog", "AXMenu", "AXMenuBar",
        "AXButton", "AXPopUpButton", "AXSearchField", "AXComboBox",
        "AXSecureTextField", "AXUnknown", "AXSidebar", "AXSourceList"
    ]
    private static let maxSelection = 64
    private static let maxAncestry = 12
    private static let maxSubtreeDepth = 4
    private static let maxSubtreeNodes = 24

    private static func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    private static func active(_ deadline: TimeInterval) -> Bool {
        now() < deadline && !IsSecureEventInputEnabled()
    }

    private static func value(_ item: AXUIElement, _ name: String, deadline: TimeInterval) -> CFTypeRef? {
        let remaining = deadline - now()
        guard remaining > 0, remaining.isFinite else { return nil }
        AXUIElementSetMessagingTimeout(item, Float(min(0.008, remaining)))
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(item, name as CFString, &result) == .success,
              now() < deadline else { return nil }
        return result
    }

    private static func element(_ raw: CFTypeRef?) -> AXUIElement? {
        guard let raw, CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        return unsafeBitCast(raw, to: AXUIElement.self)
    }

    private static func samePID(_ item: AXUIElement, pid: pid_t) -> Bool {
        var found: pid_t = -1
        return AXUIElementGetPid(item, &found) == .success && found == pid
    }

    static func safeStructuralRole(_ name: String, subrole: String?, identifier: String?) -> Bool {
        guard structuralRoles.contains(name), HIDUserActionPolicy.validFocusRole(name),
              !name.hasPrefix("AXText"), !deniedRoles.contains(name) else { return false }
        if let subrole, subrole.localizedCaseInsensitiveContains("source") ||
            subrole.localizedCaseInsensitiveContains("sidebar") || subrole == "AXUnknown" { return false }
        if let identifier, identifier.localizedCaseInsensitiveContains("sidebar") { return false }
        return true
    }

    /// A transient AX failure cannot be mistaken for an unsupported optional
    /// attribute. An unreadable sidebar marker always denies the selection.
    private static func optionalValue(_ item: AXUIElement, _ name: String,
                                      deadline: TimeInterval) -> (value: CFTypeRef?, valid: Bool) {
        let remaining = deadline - now()
        guard remaining > 0, remaining.isFinite else { return (nil, false) }
        AXUIElementSetMessagingTimeout(item, Float(min(0.008, remaining)))
        var raw: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(item, name as CFString, &raw)
        guard active(deadline) else { return (nil, false) }
        if result == .attributeUnsupported || result == .noValue { return (nil, true) }
        guard result == .success, let raw else { return (nil, false) }
        return (raw, true)
    }

    private static func optionalString(_ item: AXUIElement, _ name: String,
                                       deadline: TimeInterval) -> (value: String?, valid: Bool) {
        let raw = optionalValue(item, name, deadline: deadline)
        guard raw.valid else { return (nil, false) }
        guard let value = raw.value else { return (nil, true) }
        guard let string = value as? String else { return (nil, false) }
        return (string, true)
    }

    private static func safeRole(_ item: AXUIElement, pid: pid_t, deadline: TimeInterval) -> String? {
        guard samePID(item, pid: pid),
              let name = value(item, kAXRoleAttribute as String, deadline: deadline) as? String,
              safeStructuralRole(name, subrole: nil, identifier: nil) else { return nil }
        // Finder sidebar/source-list elements may expose the same roles as the
        // document view. Reject source-list subroles and sidebar identifiers.
        let subrole = optionalString(item, kAXSubroleAttribute as String, deadline: deadline)
        guard subrole.valid else { return nil }
        let identifier = optionalString(item, kAXIdentifierAttribute as String, deadline: deadline)
        guard identifier.valid,
              safeStructuralRole(name, subrole: subrole.value, identifier: identifier.value) else { return nil }
        return name
    }

    private static func focusRole(_ item: AXUIElement, pid: pid_t, deadline: TimeInterval) -> String? {
        guard let name = safeRole(item, pid: pid, deadline: deadline),
              name != "AXStaticText" else { return nil }
        var writable: DarwinBoolean = false
        AXUIElementSetMessagingTimeout(item, Float(max(0.001, min(0.008, deadline - now()))))
        let status = AXUIElementIsAttributeSettable(item, kAXSelectedTextAttribute as CFString, &writable)
        guard active(deadline), (status == .success || status == .attributeUnsupported || status == .noValue),
              !writable.boolValue else { return nil }
        return name
    }

    private static func sameElements(_ lhs: [AXUIElement]?, _ rhs: [AXUIElement]?) -> Bool {
        guard let lhs else { return rhs == nil }
        guard let rhs, lhs.count == rhs.count else { return false }
        return lhs.allSatisfy { item in rhs.contains { CFEqual(item, $0) } }
    }

    private static func uniqueElements(_ items: [AXUIElement]) -> Bool {
        (1...maxSelection).contains(items.count) &&
            items.indices.allSatisfy { index in
                !items[..<index].contains { CFEqual($0, items[index]) }
            }
    }

    private static func selection(_ item: AXUIElement, name: String, deadline: TimeInterval) -> SelectionAttribute {
        let remaining = deadline - now()
        guard remaining > 0 else { return .invalid }
        AXUIElementSetMessagingTimeout(item, Float(min(0.008, remaining)))
        var result: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(item, name as CFString, &result)
        guard active(deadline) else { return .invalid }
        if status == .attributeUnsupported || status == .noValue { return .unavailable }
        guard status == .success, let raw = result as? [Any] else { return .invalid }
        let items = raw.compactMap { element($0 as CFTypeRef) }
        guard items.count == raw.count else { return .invalid }
        return .elements(items)
    }

    /// Canonical file paths are compared by exact UTF-8 bytes, never Swift's
    /// Unicode-canonical String equality. Reject noncanonical escapes and
    /// malformed UTF-8 before any filesystem operation can interpret them.
    static func localPathBytes(_ url: URL) -> Data? {
        guard url.isFileURL, (url.host ?? "").isEmpty, url.user == nil, url.password == nil,
              url.port == nil, url.query == nil, url.fragment == nil else { return nil }
        let path = url.path
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard path.hasPrefix("/"), path != "/", !path.utf8.contains(0),
              path.utf8.count < Int(MAXPATHLEN),
              parts.first == "",
              parts.dropFirst().allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
        // A path that decodes from %2F, invalid bytes, or another ambiguous
        // spelling cannot reproduce the original URL from its filesystem path.
        let reconstructed = URL(fileURLWithPath: path, isDirectory: url.hasDirectoryPath)
        guard reconstructed.absoluteString.utf8.elementsEqual(url.absoluteString.utf8) else { return nil }
        return Data(path.utf8)
    }

    static func singleAuthoritativeURL(_ exposed: [URL]) -> URL? {
        guard let first = exposed.first, let key = localPathBytes(first),
              exposed.count <= maxSubtreeNodes,
              exposed.allSatisfy({ localPathBytes($0) == key }) else { return nil }
        return first
    }

    static func sameFileURLs(_ lhs: [URL], _ rhs: [URL]) -> Bool {
        guard lhs.count == rhs.count, (1...maxSelection).contains(lhs.count) else { return false }
        let a = lhs.compactMap(localPathBytes), b = rhs.compactMap(localPathBytes)
        return a.count == lhs.count && b.count == rhs.count &&
            Set(a).count == a.count && Set(b).count == b.count && Set(a) == Set(b)
    }

    static func selectionsAgree(finder: [URL], rows: [URL]?, children: [URL]?) -> Bool {
        guard rows != nil || children != nil,
              let selected = rows ?? children,
              sameFileURLs(finder, selected) else { return false }
        if let rows, !sameFileURLs(finder, rows) { return false }
        if let children, !sameFileURLs(finder, children) { return false }
        return true
    }

    private static func chain(_ child: AXUIElement, to ancestor: AXUIElement,
                              pid: pid_t, deadline: TimeInterval) -> Bool {
        var current = child
        var seen: [AXUIElement] = []
        for _ in 0..<maxAncestry {
            guard active(deadline), !seen.contains(where: { CFEqual($0, current) }),
                  safeRole(current, pid: pid, deadline: deadline) != nil else { return false }
            if CFEqual(current, ancestor) { return true }
            seen.append(current)
            guard let parent = element(value(current, kAXParentAttribute as String, deadline: deadline)),
                  !CFEqual(parent, current) else { return false }
            current = parent
        }
        return false
    }

    /// Selected rows and selected children can refer to a row and its file
    /// item respectively. In that case require both the same exact file path
    /// and a real AX parent relationship, rather than accepting two separate
    /// UI objects which happen to expose an equal URL.
    private static func sameSelectedItems(rows: [AXUIElement], rowURLs: [URL],
                                          children: [AXUIElement], childURLs: [URL],
                                          pid: pid_t, deadline: TimeInterval) -> Bool {
        guard rows.count == children.count, rows.count == rowURLs.count,
              children.count == childURLs.count else { return false }
        for (index, row) in rows.enumerated() {
            guard let key = localPathBytes(rowURLs[index]),
                  let childIndex = childURLs.firstIndex(where: { localPathBytes($0) == key }) else { return false }
            let child = children[childIndex]
            if CFEqual(row, child) { continue }
            guard chain(child, to: row, pid: pid, deadline: deadline) ||
                  chain(row, to: child, pid: pid, deadline: deadline) else { return false }
        }
        return true
    }

    private static func descendantsURL(_ selected: AXUIElement, pid: pid_t,
                                       deadline: TimeInterval) -> URL? {
        var stack: [(AXUIElement, Int)] = [(selected, 0)]
        var seen: [AXUIElement] = []
        var exposed: [URL] = []
        while let (current, depth) = stack.popLast() {
            guard active(deadline), seen.count < maxSubtreeNodes,
                  !seen.contains(where: { CFEqual($0, current) }),
                  let role = safeRole(current, pid: pid, deadline: deadline) else { return nil }
            seen.append(current)
            // Labels must never authorize a path by their text. Their
            // enclosing row/image can provide a real AXURL instead.
            if role == "AXStaticText" || role.hasPrefix("AXText") { continue }
            let urlResult = optionalValue(current, kAXURLAttribute as String, deadline: deadline)
            guard urlResult.valid else { return nil }
            if let raw = urlResult.value {
                let url: URL?
                if let direct = raw as? URL { url = direct }
                else if let string = raw as? String { url = URL(string: string) }
                else { return nil }
                guard let url, localPathBytes(url) != nil else { return nil }
                exposed.append(url)
            }
            // Leaf labels may exist under a selected Finder row; they must
            // never supply a file identity by their name or text.
            let childResult = optionalValue(current, kAXChildrenAttribute as String, deadline: deadline)
            guard childResult.valid else { return nil }
            if let raw = childResult.value {
                guard let rawChildren = raw as? [Any],
                      rawChildren.count <= maxSubtreeNodes,
                      rawChildren.count + seen.count + stack.count <= maxSubtreeNodes,
                      rawChildren.isEmpty || depth < maxSubtreeDepth else { return nil }
                for rawChild in rawChildren.reversed() {
                    guard let child = element(rawChild as CFTypeRef) else { return nil }
                    stack.append((child, depth + 1))
                }
            }
        }
        return singleAuthoritativeURL(exposed)
    }

    private static func captureAX(pid: pid_t, deadline: TimeInterval) -> AXCapture? {
        guard active(deadline), currentFinder(pid) else { return nil }
        let app = AXUIElementCreateApplication(pid)
        guard let focus = element(value(app, kAXFocusedUIElementAttribute as String, deadline: deadline)),
              let window = element(value(app, kAXFocusedWindowAttribute as String, deadline: deadline)),
              safeRole(window, pid: pid, deadline: deadline) == "AXWindow",
              let role = focusRole(focus, pid: pid, deadline: deadline),
              chain(focus, to: window, pid: pid, deadline: deadline) else { return nil }
        var current = focus
        var visited: [AXUIElement] = []
        for _ in 0..<maxAncestry {
            guard active(deadline), !visited.contains(where: { CFEqual($0, current) }),
                  let currentRole = safeRole(current, pid: pid, deadline: deadline) else { return nil }
            visited.append(current)
            if contentRoles.contains(currentRole) {
                let rowResult = selection(current, name: kAXSelectedRowsAttribute as String, deadline: deadline)
                let childResult = selection(current, name: kAXSelectedChildrenAttribute as String, deadline: deadline)
                if case .invalid = rowResult { return nil }
                if case .invalid = childResult { return nil }
                let rows: [AXUIElement]? = {
                    if case .elements(let items) = rowResult { return items }
                    return nil
                }()
                let children: [AXUIElement]? = {
                    if case .elements(let items) = childResult { return items }
                    return nil
                }()
                if rows != nil || children != nil {
                    guard (rows?.isEmpty == false || children?.isEmpty == false),
                          (rows == nil || uniqueElements(rows!)),
                          (children == nil || uniqueElements(children!)) else { return nil }
                    func extract(_ items: [AXUIElement]?) -> [URL]? {
                        guard let items else { return nil }
                        var urls: [URL] = []
                        for item in items {
                            guard chain(item, to: current, pid: pid, deadline: deadline),
                                  let url = descendantsURL(item, pid: pid, deadline: deadline) else { return nil }
                            urls.append(url)
                        }
                        return urls
                    }
                    let rowURLs = extract(rows)
                    let childURLs = extract(children)
                    guard (rows == nil || rowURLs != nil),
                          (children == nil || childURLs != nil),
                          let selected = rowURLs ?? childURLs,
                          selectionsAgree(finder: selected, rows: rowURLs, children: childURLs),
                          (rows == nil || children == nil ||
                           sameSelectedItems(rows: rows!, rowURLs: rowURLs!, children: children!,
                                             childURLs: childURLs!, pid: pid, deadline: deadline)),
                          chain(current, to: window, pid: pid, deadline: deadline),
                          active(deadline), currentFinder(pid) else { return nil }
                    return AXCapture(focus: focus, window: window, container: current, role: role,
                                     rows: rows, children: children, urls: selected)
                }
            }
            if CFEqual(current, window) { break }
            guard let parent = element(value(current, kAXParentAttribute as String, deadline: deadline)),
                  !CFEqual(parent, current) else { return nil }
            current = parent
        }
        return nil
    }

    private static func sameAX(_ lhs: AXCapture, _ rhs: AXCapture) -> Bool {
        lhs.role == rhs.role &&
            CFEqual(lhs.focus, rhs.focus) && CFEqual(lhs.window, rhs.window) &&
            CFEqual(lhs.container, rhs.container) &&
            sameElements(lhs.rows, rhs.rows) && sameElements(lhs.children, rhs.children) &&
            sameFileURLs(lhs.urls, rhs.urls)
    }

    private static func currentFinder(_ pid: pid_t) -> Bool {
        guard pid > 0, let app = NSWorkspace.shared.frontmostApplication else { return false }
        return app.processIdentifier == pid && app.bundleIdentifier == "com.apple.finder" &&
            app.bundleURL?.path == "/System/Library/CoreServices/Finder.app"
    }

    private static func automationTarget() -> NSAppleEventDescriptor? {
        guard getuid() != 0, geteuid() == getuid(), !IsSecureEventInputEnabled() else { return nil }
        let candidates = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").filter {
            $0.processIdentifier > 0 && $0.bundleURL?.path == "/System/Library/CoreServices/Finder.app"
        }
        guard candidates.count == 1, let pid = candidates.first?.processIdentifier else { return nil }
        return NSAppleEventDescriptor(processIdentifier: pid)
    }

    /// Nonprompting query for the Automation permission required by selection
    /// reads. Missing permission always keeps Finder actions disabled.
    public static func automationStatus() -> OSStatus {
        guard let desc = automationTarget()?.aeDesc else { return OSStatus(procNotFound) }
        return AEDeterminePermissionToAutomateTarget(desc, AEEventClass(kAECoreSuite),
                                                     AEEventID(kAEGetData), false)
    }

    /// Call ONLY from an explicit, user-initiated app menu action. This method
    /// may show the system Automation consent dialog; capture() never does.
    @discardableResult
    public static func requestAutomationConsent() -> OSStatus {
        guard let desc = automationTarget()?.aeDesc else { return OSStatus(procNotFound) }
        return AEDeterminePermissionToAutomateTarget(desc, AEEventClass(kAECoreSuite),
                                                     AEEventID(kAEGetData), true)
    }

    /// Finder's dictionary identifies 'sele' (front-window selection) and
    /// 'pURL' (item URL). Never launch Finder or solicit consent here.
    private static func finderURLs(pid: pid_t, deadline: TimeInterval) -> [URL]? {
        let target = NSAppleEventDescriptor(processIdentifier: pid)
        guard let desc = target.aeDesc, currentFinder(pid), active(deadline),
              AEDeterminePermissionToAutomateTarget(desc, AEEventClass(kAECoreSuite),
                                                    AEEventID(kAEGetData), false) == noErr else { return nil }
        func property(_ code: OSType, of container: NSAppleEventDescriptor) -> NSAppleEventDescriptor? {
            let spec = NSAppleEventDescriptor.record()
            spec.setDescriptor(NSAppleEventDescriptor(typeCode: OSType(cProperty)), forKeyword: AEKeyword(keyAEDesiredClass))
            spec.setDescriptor(NSAppleEventDescriptor(enumCode: OSType(formPropertyID)), forKeyword: AEKeyword(keyAEKeyForm))
            spec.setDescriptor(NSAppleEventDescriptor(typeCode: code), forKeyword: AEKeyword(keyAEKeyData))
            spec.setDescriptor(container, forKeyword: AEKeyword(keyAEContainer))
            return spec.coerce(toDescriptorType: DescType(typeObjectSpecifier))
        }
        guard let selection = property(0x73656c65, of: NSAppleEventDescriptor.null()),
              let urlSpec = property(0x7055524c, of: selection) else { return nil }
        let event = NSAppleEventDescriptor(eventClass: AEEventClass(kAECoreSuite), eventID: AEEventID(kAEGetData),
                                           targetDescriptor: target, returnID: AEReturnID(kAutoGenerateReturnID),
                                           transactionID: AETransactionID(kAnyTransactionID))
        event.setParam(urlSpec, forKeyword: AEKeyword(keyDirectObject))
        let remaining = deadline - now()
        guard remaining > 0,
              let reply = try? event.sendEvent(options: [.waitForReply, .neverInteract, .dontRecord],
                                               timeout: min(remaining, 0.04)),
              active(deadline), currentFinder(pid),
              reply.paramDescriptor(forKeyword: AEKeyword(keyErrorNumber))?.int32Value ?? 0 == 0,
              let data = reply.paramDescriptor(forKeyword: AEKeyword(keyDirectObject)),
              data.descriptorType == DescType(typeAEList),
              (1...maxSelection).contains(data.numberOfItems) else { return nil }
        var urls: [URL] = []
        for index in 1...data.numberOfItems {
            guard active(deadline), let item = data.atIndex(index),
                  let string = item.stringValue,
                  let url = URL(string: string), localPathBytes(url) != nil else { return nil }
            urls.append(url)
        }
        return urls
    }

    /// Agree the same focused Finder window and exact selected file URLs via
    /// AX and Finder Apple Events, then repeat AX after the reply. A changed
    /// focus, list, row identity or filename aborts the operation.
    public static func capture(processID: pid_t, deadline: TimeInterval) -> Snapshot? {
        guard getuid() != 0, geteuid() == getuid(), AXIsProcessTrusted(),
              currentFinder(processID), active(deadline),
              let first = captureAX(pid: processID, deadline: deadline),
              let finder = finderURLs(pid: processID, deadline: deadline),
              sameFileURLs(first.urls, finder),
              let second = captureAX(pid: processID, deadline: deadline),
              sameAX(first, second), sameFileURLs(finder, second.urls),
              currentFinder(processID), active(deadline) else { return nil }
        return Snapshot(processID: processID, role: second.role, urls: finder,
                        focused: second.focus, window: second.window,
                        container: second.container, rows: second.rows, children: second.children)
    }
}
