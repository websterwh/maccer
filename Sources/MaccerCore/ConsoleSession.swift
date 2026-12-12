import CoreGraphics
import Foundation
import IOKit

/// Console ownership and login completion can both remain true during lock.
/// The lock indication is optional on an unlocked desktop. Treat it only as
/// an additional veto, never as a replacement for Secure Input or audit checks.
public enum ConsoleSession {
    public static func current() -> Bool {
        accepts(CGSessionCopyCurrentDictionary() as NSDictionary?, uid: getuid())
    }

    // Cache only the registry root handle, never permission or lock state.
    // IOConsoleUsers is a registry property. No HID service is opened.
    private static let root = IORegistryGetRootEntry(kIOMainPortDefault)
    public static func inputAllowed() -> Bool {
        var info = auditinfo_addr()
        guard getaudit_addr(&info, Int32(MemoryLayout<auditinfo_addr>.size)) == 0,
              info.ai_asid > 0, root != 0,
              let sessions = IORegistryEntryCreateCFProperty(root, "IOConsoleUsers" as CFString,
                  kCFAllocatorDefault, 0)?.takeRetainedValue() as? [NSDictionary] else { return false }
        return acceptsInput(sessions, uid: getuid(), audit: info.ai_asid)
    }

    static func acceptsInput(_ sessions: [NSDictionary], uid: uid_t, audit: Int32) -> Bool {
        guard audit > 0, sessions.count <= 64 else { return false }
        var seen = false
        for session in sessions {
            guard let active = session["kCGSSessionOnConsoleKey"] as? NSNumber,
                  CFGetTypeID(active) == CFBooleanGetTypeID() else { return false }
            if !active.boolValue { continue }
            guard !seen, accepts(session, uid: uid),
                  let id = session["kCGSSessionAuditIDKey"] as? NSNumber,
                  CFGetTypeID(id) == CFNumberGetTypeID(), id == NSNumber(value: audit) else { return false }
            seen = true
        }
        return seen
    }

    static func accepts(_ session: NSDictionary?, uid: uid_t) -> Bool {
        guard uid != 0, let session,
              let owner = session["kCGSSessionUserIDKey"] as? NSNumber,
              CFGetTypeID(owner) == CFNumberGetTypeID(), owner == NSNumber(value: uid),
              let console = session["kCGSSessionOnConsoleKey"] as? NSNumber,
              let login = session["kCGSessionLoginDoneKey"] as? NSNumber,
              CFGetTypeID(console) == CFBooleanGetTypeID(), console.boolValue,
              CFGetTypeID(login) == CFBooleanGetTypeID(), login.boolValue else { return false }
        guard let lock = session["CGSSessionScreenIsLocked"] else { return true }
        guard let flag = lock as? NSNumber else { return false }
        return CFGetTypeID(flag) == CFBooleanGetTypeID() && !flag.boolValue
    }
}
