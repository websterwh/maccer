import Darwin
import Foundation

/// This module is linked only into the GUI app, never the privileged HID
/// helper. It does not execute a shell, follow symlinks, or accept a path
/// from the device helper. URLs must come from an authoritative Finder
/// selection in the user's process.
public final class FinderDeletionTransaction {
    public struct Result: Equatable {
        public let removed: Int
        public let completed: Bool
        public let recoveryDirectories: [URL]
    }

    private struct Identity: Equatable {
        let device: dev_t
        let inode: ino_t
        let generation: UInt32
        let type: mode_t
        let owner: uid_t
        let birthSeconds: Int
        let birthNanos: Int
        init(_ info: stat) {
            device = info.st_dev; inode = info.st_ino; generation = info.st_gen
            type = info.st_mode & S_IFMT; owner = info.st_uid
            birthSeconds = info.st_birthtimespec.tv_sec
            birthNanos = info.st_birthtimespec.tv_nsec
        }
    }

    private final class Tree {
        let identity: Identity
        let children: [String: Tree]?
        init(identity: Identity, children: [String: Tree]? = nil) {
            self.identity = identity; self.children = children
        }
    }

    private final class Target {
        let url: URL
        let parent: Int32
        let leaf: String
        let pinned: Int32
        let identity: Identity
        var tree: Tree?
        var stageName: String?
        var stageFD: Int32 = -1
        var stageIdentity: Identity?
        var staged = false
        init(url: URL, parent: Int32, leaf: String, pinned: Int32, identity: Identity) {
            self.url = url; self.parent = parent; self.leaf = leaf
            self.pinned = pinned; self.identity = identity
        }
        deinit {
            if stageFD >= 0 { close(stageFD) }
            close(pinned); close(parent)
        }
        func matches(_ directory: Int32, _ name: String) -> Bool {
            var info = stat(), pin = stat()
            return fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 &&
                fstat(pinned, &pin) == 0 && Identity(info) == identity && Identity(pin) == identity
        }
        func matchesOriginalPath() -> Bool {
            // A parent directory might have been renamed after pinning.
            // Re-open the original URL without following symlinks and
            // compare both the parent and selected inode before staging.
            guard let current = try? FinderDeletionTransaction.pin(url),
                  current.identity == identity else { return false }
            var a = stat(), b = stat()
            return fstat(parent, &a) == 0 && fstat(current.parent, &b) == 0 &&
                Identity(a) == Identity(b) && matches(parent, leaf)
        }
        func stageNameMatches() -> Bool {
            guard let name = stageName, let id = stageIdentity else { return false }
            var info = stat(), opened = stat()
            return fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 &&
                fstat(stageFD, &opened) == 0 && Identity(info) == id && Identity(opened) == id
        }
        var recoveryURL: URL? {
            stageName.map { url.deletingLastPathComponent().appendingPathComponent($0, isDirectory: true) }
        }
    }

    private let targets: [Target]
    private var consumed = false
    public var urls: [URL] { targets.map(\.url) }

    public init(selection: [URL], home: URL = FileManager.default.homeDirectoryForCurrentUser) throws {
        guard getuid() != 0, geteuid() == getuid(), (1...64).contains(selection.count) else { throw Failure.unsafe }
        guard home.isFileURL, let resolvedHome = realpath(home.path, nil) else { throw Failure.unsafe }
        defer { free(resolvedHome) }
        let homePath = String(cString: resolvedHome)
        guard homePath.hasPrefix("/"), homePath != "/" else { throw Failure.unsafe }
        var paths = Set<String>()
        for url in selection {
            let path = url.path
            let components = path.split(separator: "/", omittingEmptySubsequences: false)
            guard url.isFileURL, (url.host ?? "").isEmpty, url.query == nil, url.fragment == nil,
                  path.hasPrefix("/"), path != "/", !path.utf8.contains(0),
                  components.first == "", components.dropFirst().allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
                  path != homePath, path != home.path,
                  !homePath.hasPrefix(path + "/"), paths.insert(path).inserted else { throw Failure.unsafe }
        }
        // A parent and descendant must not be staged or deleted separately.
        for path in paths where paths.contains(where: { $0 != path && path.hasPrefix($0 + "/") }) {
            throw Failure.unsafe
        }
        targets = try selection.map(Self.pin)
    }

    public enum Failure: Error { case unsafe, changed, inaccessible }

    private static func pin(_ url: URL) throws -> Target {
        let components = url.pathComponents
        guard components.count > 1, components[0] == "/", let leaf = components.last,
              components.dropFirst().allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("/") })
        else { throw Failure.unsafe }
        var parent = open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { throw Failure.inaccessible }
        var pinned: Int32 = -1
        var transfer = false
        defer { if !transfer { if pinned >= 0 { close(pinned) }; close(parent) } }
        for part in components.dropFirst().dropLast() {
            let next = openat(parent, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { throw Failure.inaccessible }
            close(parent); parent = next
        }
        var info = stat(), parentInfo = stat()
        guard fstatat(parent, leaf, &info, AT_SYMLINK_NOFOLLOW) == 0, fstat(parent, &parentInfo) == 0,
              info.st_uid == getuid(), info.st_dev == parentInfo.st_dev,
              [mode_t(S_IFREG), mode_t(S_IFDIR)].contains(info.st_mode & S_IFMT) else { throw Failure.unsafe }
        // Finder aliases and symlinks have ambiguous resolution semantics.
        // Do not risk deleting the resolved target rather than the item.
        guard let values = try? url.resourceValues(forKeys: [.isAliasFileKey, .isSymbolicLinkKey]),
              values.isAliasFile == false, values.isSymbolicLink == false else { throw Failure.unsafe }
        pinned = openat(parent, leaf, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        var actual = stat()
        guard pinned >= 0, fstat(pinned, &actual) == 0, Identity(info) == Identity(actual) else { throw Failure.changed }
        let target = Target(url: url, parent: parent, leaf: leaf, pinned: pinned, identity: Identity(actual))
        transfer = true
        return target
    }

    /// Recheck all identities before taking any action. A renamed/replaced
    /// path cannot redirect a deletion to a different inode.
    public func stillMatchesSelection(_ selection: [URL]) -> Bool {
        guard selection.count == targets.count, Set(selection.map(\.path)) == Set(targets.map { $0.url.path }) else { return false }
        return targets.allSatisfy { $0.matchesOriginalPath() }
    }

    private func stage(_ target: Target) -> Bool {
        guard target.matchesOriginalPath() else { return false }
        let name = ".maccer-delete-" + UUID().uuidString.lowercased()
        guard mkdirat(target.parent, name, 0o700) == 0 else { return false }
        target.stageName = name
        target.stageFD = openat(target.parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        var info = stat()
        guard target.stageFD >= 0, fstat(target.stageFD, &info) == 0,
              info.st_uid == getuid(), info.st_mode & 0o777 == 0o700 else { return false }
        target.stageIdentity = Identity(info)
        guard target.stageNameMatches(),
              target.matches(target.parent, target.leaf),
              renameatx_np(target.parent, target.leaf, target.stageFD, "item", UInt32(RENAME_EXCL)) == 0 else { return false }
        target.staged = true
        // Even if the source path was exchanged between check and rename,
        // nothing is deleted until the moved object matches the pinned inode.
        return target.matches(target.stageFD, "item")
    }

    private func recover(_ target: Target) -> URL? {
        guard let name = target.stageName else { return nil }
        if target.staged {
            // Never overwrite a new file at the original location.
            guard renameatx_np(target.stageFD, "item", target.parent, target.leaf, UInt32(RENAME_EXCL)) == 0 else {
                return target.recoveryURL
            }
            target.staged = false
        }
        if target.stageNameMatches(), unlinkat(target.parent, name, AT_REMOVEDIR) == 0 {
            target.stageName = nil; return nil
        }
        return target.recoveryURL
    }

    private static func entries(_ directory: Int32) -> Set<String>? {
        // Use a separately opened description, rather than dup (which would
        // share the directory's read offset with later validation passes).
        let scan = openat(directory, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard scan >= 0 else { return nil }
        guard let stream = fdopendir(scan) else { close(scan); return nil }
        defer { closedir(stream) }
        var names = Set<String>()
        while true {
            errno = 0
            guard let entry = readdir(stream) else { return errno == 0 ? names : nil }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(validatingUTF8: $0) }
            }
            guard let name else { return nil }
            if name == "." || name == ".." { continue }
            guard !name.isEmpty, !name.contains("/"), names.insert(name).inserted,
                  names.count <= 32768 else { return nil }
        }
    }

    private static func identity(at parent: Int32, name: String) -> Identity? {
        var info = stat()
        guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return nil }
        return Identity(info)
    }

    private static func scan(parent: Int32, name: String, device: dev_t, depth: Int,
                             budget: inout Int, valid: () -> Bool) -> Tree? {
        guard valid(), depth <= 64, budget > 0,
              let id = identity(at: parent, name: name), id.device == device, id.owner == getuid() else { return nil }
        budget -= 1
        if id.type == S_IFREG || id.type == S_IFLNK { return Tree(identity: id) }
        guard id.type == S_IFDIR else { return nil }
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var actual = stat()
        guard fstat(fd, &actual) == 0, Identity(actual) == id, let names = entries(fd) else { return nil }
        var children: [String: Tree] = [:]
        for child in names {
            guard let node = scan(parent: fd, name: child, device: device, depth: depth + 1,
                                  budget: &budget, valid: valid) else { return nil }
            children[child] = node
        }
        guard entries(fd) == names else { return nil }
        return Tree(identity: id, children: children)
    }

    private static func purge(parent: Int32, name: String, tree: Tree, valid: () -> Bool) -> Bool {
        guard valid(), identity(at: parent, name: name) == tree.identity else { return false }
        guard let children = tree.children else {
            // unlinkat on a symlink removes the link itself, never its target.
            return unlinkat(parent, name, 0) == 0
        }
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var actual = stat()
        guard fstat(fd, &actual) == 0, Identity(actual) == tree.identity,
              entries(fd) == Set(children.keys) else { return false }
        for (child, node) in children {
            guard purge(parent: fd, name: child, tree: node, valid: valid) else { return false }
        }
        guard entries(fd)?.isEmpty == true, identity(at: parent, name: name) == tree.identity else { return false }
        return unlinkat(parent, name, AT_REMOVEDIR) == 0
    }

    /// Staging is reversible; purge is not. Check cancellation before every
    /// stage and every purge, restore all surviving items on failure, and
    /// never retry automatically. Recursion uses a bounded inode manifest,
    /// descriptor-relative operations, no symlink traversal or mount crossing.
    public func execute(stillAuthorized: () -> Bool) -> Result {
        guard !consumed, getuid() != 0, geteuid() == getuid() else {
            return Result(removed: 0, completed: false, recoveryDirectories: [])
        }
        consumed = true
        var removed = 0
        func failure() -> Result {
            Result(removed: removed, completed: false, recoveryDirectories: targets.reversed().compactMap(recover))
        }
        guard stillAuthorized(), targets.allSatisfy({ $0.matchesOriginalPath() }) else { return failure() }
        var budget = 32768
        for target in targets {
            guard let tree = Self.scan(parent: target.parent, name: target.leaf, device: target.identity.device,
                                       depth: 0, budget: &budget, valid: stillAuthorized),
                  tree.identity == target.identity else { return failure() }
            target.tree = tree
        }
        for target in targets {
            guard stillAuthorized(), stage(target) else { return failure() }
        }
        // Preflight the whole staged set before irreversible removal.
        guard stillAuthorized(), targets.allSatisfy({ $0.stageNameMatches() && $0.matches($0.stageFD, "item") }) else { return failure() }
        for target in targets {
            guard stillAuthorized(), target.stageNameMatches(), target.matches(target.stageFD, "item"), let tree = target.tree,
                  Self.purge(parent: target.stageFD, name: "item", tree: tree, valid: stillAuthorized) else { return failure() }
            target.staged = false
            removed += 1
        }
        let recovery = targets.compactMap(recover)
        return Result(removed: removed, completed: recovery.isEmpty, recoveryDirectories: recovery)
    }
}
