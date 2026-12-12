import Darwin
import Foundation

// Compile alongside Tools/HIDPilot/BrokerPeerAuthority.swift to exercise
// exactly the shipped peer-authentication logic.
// All peers are ordinary test processes. No helper elevation or HID access.
@main
struct BrokerPeerAuthoritySmoke {
    static func require(_ condition: @autoclosure () -> Bool, _ message: String) {
        guard condition() else { fputs("FAIL: \(message)\n", stderr); exit(1) }
    }

    private static func address(_ path: String) -> sockaddr_un {
        var result = sockaddr_un()
        let encoded = Array(path.utf8) + [0]
        require(encoded.count <= MemoryLayout.size(ofValue: result.sun_path),
                "test socket name too long")
        result.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        result.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &result.sun_path) {
            $0.copyBytes(from: encoded)
        }
        return result
    }

    private static func connect(_ path: String) -> Int32 {
        var address = address(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if result != 0 { close(fd); return -1 }
        return fd
    }

    private static func listener(_ path: String) -> Int32 {
        var address = address(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if result != 0 || chmod(path, 0o600) != 0 || listen(fd, 2) != 0 {
            close(fd); unlink(path); return -1
        }
        return fd
    }

    static func main() throws {
        // A hosted CI service may not have an authenticated user audit
        // session. Do not claim a positive peer test in that environment.
        var audit = auditinfo_addr()
        guard getuid() != 0, getaudit_addr(&audit, Int32(MemoryLayout<auditinfo_addr>.size)) == 0,
              audit.ai_asid > 0, audit.ai_auid == getuid() else { exit(77) }
        if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--server" {
            let path = CommandLine.arguments[2]
            let server = listener(path)
            require(server >= 0, "could not start disposable child broker")
            defer { close(server) }
            for _ in 0..<3 {
                let peer = accept(server, nil, nil)
                require(peer >= 0, "child broker could not accept")
                var incoming: UInt8 = 0
                let readCount = withUnsafeMutableBytes(of: &incoming) {
                    Darwin.read(peer, $0.baseAddress, 1)
                }
                let reply: UInt8 = 1
                require(readCount == 1 && incoming == 42,
                        "child broker received incorrect proof request")
                require(withUnsafeBytes(of: reply) {
                    Darwin.write(peer, $0.baseAddress, 1)
                } == 1, "child broker could not respond")
                close(peer)
            }
            return
        }

        // macOS sun_path is short (~104 bytes); use a tiny disposable /tmp
        // directory instead of the much longer $TMPDIR var/folders path.
        let base = URL(fileURLWithPath: "/tmp")
            .appendingPathComponent("mcp-\(UUID().uuidString.lowercased().prefix(8))")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        require(chmod(base.path, 0o700) == 0, "could not secure test directory")
        defer { try? FileManager.default.removeItem(at: base) }
        let path = base.appendingPathComponent("actions.sock").path
        let server = listener(path)
        require(server >= 0, "could not create disposable socket")
        defer { close(server) }
        guard let executable = BrokerPeerAuthority.processPath(pid: getpid()) else {
            fatalError("could not inspect test process path")
        }
        require(BrokerPeerAuthority.processIdentity(pid: getpid()) != nil,
                "kernel process identity unavailable")
        require(BrokerPeerAuthority(
            owner: getuid(), appPID: getpid(), expectedExecutable: "/invalid/Maccer",
            socketPath: path) == nil, "accepted false executable")
        require(BrokerPeerAuthority(
            owner: getuid() + 1, appPID: getpid(), expectedExecutable: executable,
            socketPath: path) == nil, "accepted wrong UID")
        guard let authority = BrokerPeerAuthority(
            owner: getuid(), appPID: getpid(), expectedExecutable: executable,
            socketPath: path) else { fatalError("could not initialize self-peer fixture") }

        for _ in 0..<2 {
            let client = connect(path)
            require(client >= 0, "self-client connect failed")
            let accepted = accept(server, nil, nil)
            require(accepted >= 0, "accept failed")
            require(authority.authenticate(fd: accepted), "kernel self peer was rejected")
            require(authority.authenticate(fd: accepted), "repeated peer generation changed")
            close(client)
            close(accepted)
        }

        let client = connect(path)
        require(client >= 0, "replacement test connect failed")
        let accepted = accept(server, nil, nil)
        require(accepted >= 0, "replacement test accept failed")
        defer { close(client); close(accepted) }
        let replacement = base.appendingPathComponent("old.sock").path
        require(rename(path, replacement) == 0, "could not move original test socket")
        let substituted = listener(path)
        require(substituted >= 0, "could not create replacement test socket")
        require(!authority.authenticate(fd: accepted), "replaced same-UID socket accepted")
        close(substituted)
        unlink(path)
        require(rename(replacement, path) == 0, "could not restore test socket")
        require(authority.authenticate(fd: accepted), "original socket identity not restored")
        require(chmod(path, 0o666) == 0, "could not downgrade test socket")
        require(!authority.authenticate(fd: accepted), "world-writable socket accepted")

        // Exercise the actual direction of the privileged helper -> GUI app
        // connection with TWO distinct ordinary processes (no elevation).
        // The broker process owns the listener and the parent checks its
        // kernel peer token before/after both request replies.
        let childSocket = base.appendingPathComponent("other.sock").path
        let child = Process()
        child.executableURL = URL(fileURLWithPath: executable)
        child.arguments = ["--server", childSocket]
        try child.run()
        defer {
            if child.isRunning { child.terminate(); child.waitUntilExit() }
        }
        var childAuthority: BrokerPeerAuthority?
        for _ in 0..<100 {
            childAuthority = BrokerPeerAuthority(
                owner: getuid(), appPID: child.processIdentifier,
                expectedExecutable: executable, socketPath: childSocket)
            if childAuthority != nil { break }
            usleep(10_000)
        }
        guard let childAuthority else { fatalError("child broker was not ready") }
        for _ in 0..<2 {
            let client = connect(childSocket)
            require(client >= 0, "cross-process client could not connect")
            require(childAuthority.authenticate(fd: client),
                    "real child broker audit identity was rejected")
            let request: UInt8 = 42
            require(withUnsafeBytes(of: request) {
                Darwin.write(client, $0.baseAddress, 1)
            } == 1, "cross-process request failed")
            var reply: UInt8 = 0
            require(withUnsafeMutableBytes(of: &reply) {
                Darwin.read(client, $0.baseAddress, 1)
            } == 1 && reply == 1, "cross-process reply failed")
            // The child immediately closes each one-request socket, as the
            // actual broker does. A reply must remain valid by pinned token
            // and live process birth even if LOCAL_PEERTOKEN is no longer
            // readable on the disconnected descriptor.
            require(childAuthority.stillAuthenticated(),
                    "broker identity was lost after its legitimate reply")
            close(client)
        }
        let remaining = connect(childSocket)
        require(remaining >= 0, "could not retain child broker peer descriptor")
        child.terminate()
        child.waitUntilExit()
        require(!childAuthority.stillAuthenticated(),
                "exited broker PID reused a stale connected descriptor")
        close(remaining)

        print("PASS: kernel PID generation/audit token, exact executable, pinned socket inode, permission transitions")
    }
}
