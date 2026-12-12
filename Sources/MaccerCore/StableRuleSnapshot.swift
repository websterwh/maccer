import Darwin
import Foundation

/// Both sides of the HID boundary read a bounded, stable user-owned
/// regular file, then independently hash the exact same bytes. A file
/// replacement or in-place edit during the read is not a valid snapshot.
public enum StableRuleSnapshot {
    private struct Revision: Equatable {
        let device: dev_t
        let inode: ino_t
        let generation: UInt32
        let mode: mode_t
        let owner: uid_t
        let links: nlink_t
        let size: off_t
        let modifiedSeconds: Int
        let modifiedNanos: Int
        let changedSeconds: Int
        let changedNanos: Int

        init(_ s: stat) {
            device = s.st_dev; inode = s.st_ino; generation = s.st_gen
            mode = s.st_mode; owner = s.st_uid; links = s.st_nlink; size = s.st_size
            modifiedSeconds = s.st_mtimespec.tv_sec; modifiedNanos = s.st_mtimespec.tv_nsec
            changedSeconds = s.st_ctimespec.tv_sec; changedNanos = s.st_ctimespec.tv_nsec
        }

        func eligible(owner expected: uid_t, limit: Int) -> Bool {
            owner == expected && links == 1 && mode & S_IFMT == S_IFREG &&
                mode & 0o022 == 0 && size >= 0 && size <= limit
        }
    }

    public static func read(path: String, owner: uid_t) throws -> Data {
        try read(path: path, owner: owner, afterChunk: nil)
    }

    // Fixture hook is internal and never supplied by either real backend.
    static func read(path: String, owner: uid_t, afterChunk: (() -> Void)?) throws -> Data {
        let limit = 8 * 1024 * 1024
        let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw RuleError.invalid("Cannot open rules snapshot") }
        defer { Darwin.close(fd) }
        var initial = stat(), named = stat()
        guard fstat(fd, &initial) == 0, lstat(path, &named) == 0 else {
            throw RuleError.invalid("Cannot identify rules snapshot")
        }
        let revision = Revision(initial)
        guard revision.eligible(owner: owner, limit: limit), Revision(named) == revision else {
            throw RuleError.invalid("Rules snapshot must be a stable, user-owned regular file")
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        var data = Data()
        while data.count <= limit {
            let next = try handle.read(upToCount: min(64 * 1024, limit + 1 - data.count)) ?? Data()
            if next.isEmpty { break }
            data.append(next)
            afterChunk?()
        }
        var final = stat()
        guard data.count <= limit, data.count == revision.size,
              fstat(fd, &final) == 0, lstat(path, &named) == 0,
              Revision(final) == revision, Revision(named) == revision else {
            throw RuleError.invalid("Rules snapshot changed while reading")
        }
        return data
    }
}
