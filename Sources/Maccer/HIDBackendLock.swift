import Foundation
import Darwin

/// Cooperating backends hold this lock for the lifetime of their input
/// interception. Never remove it: replacing the inode would defeat locking.
final class HIDBackendLock {
    private var descriptor: Int32 = -1
    static let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Maccer/backend.lock")

    static func openFile() -> Int32 {
        let fd = Darwin.open(url.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return -1 }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(),
              info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
            Darwin.close(fd)
            return -1
        }
        return fd
    }

    func acquire() -> Bool {
        if descriptor >= 0 { return true }
        let fd = Self.openFile()
        guard fd >= 0 else { return false }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(fd)
            return false
        }
        descriptor = fd
        return true
    }

    func release() {
        if descriptor >= 0 { Darwin.close(descriptor); descriptor = -1 }
    }

    deinit { release() }
}
