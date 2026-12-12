import CoreGraphics
import Foundation

/// Console ownership and login completion can both remain true during lock.
/// The lock indication is optional on an unlocked desktop. Treat it only as
/// an additional veto, never as a replacement for Secure Input or audit checks.
public enum ConsoleSession {
    public static func current() -> Bool {
        accepts(CGSessionCopyCurrentDictionary() as NSDictionary?, uid: getuid())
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
