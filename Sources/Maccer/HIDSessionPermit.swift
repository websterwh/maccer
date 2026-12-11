import Foundation
import Darwin

/// A short-lived, process-owned authorization for exactly one helper
/// session. The file contains no input, configuration, or secret data.
/// The helper must observe the exclusive lease throughout its lifetime.
final class HIDSessionPermit {
    let token: String
    private let url: URL
    private var descriptor: Int32

    init() throws {
        token = UUID().uuidString.lowercased()
        url = HIDBackendLock.url.deletingLastPathComponent().appendingPathComponent("hid-session-" + token + ".lock")
        descriptor = Darwin.open(url.path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(descriptor)
            descriptor = -1
            try? FileManager.default.removeItem(at: url)
            throw CocoaError(.fileWriteUnknown)
        }
    }

    func revoke() {
        guard descriptor >= 0 else { return }
        // Unlink before releasing so a new helper cannot open this permit.
        try? FileManager.default.removeItem(at: url)
        Darwin.close(descriptor)
        descriptor = -1
    }

    deinit { revoke() }
}
