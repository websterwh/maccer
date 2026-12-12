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

    /// Track regular-file metadata changes even when another writer restores
    /// the original size and mtime after replacing bytes. Rename can itself
    /// update ctime, so a verified selected root file is rebased immediately
    /// after its move into the private stage, never before that move.
    private struct FileRevision: Equatable {
        let size: off_t
        let modifiedSeconds: Int
        let modifiedNanos: Int
        let changedSeconds: Int
        let changedNanos: Int
        init(_ info: stat) {
            size = info.st_size
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanos = info.st_mtimespec.tv_nsec
            changedSeconds = info.st_ctimespec.tv_sec
            changedNanos = info.st_ctimespec.tv_nsec
        }
        func sameDataAndMTime(as other: FileRevision) -> Bool {
            size == other.size && modifiedSeconds == other.modifiedSeconds &&
                modifiedNanos == other.modifiedNanos
        }
    }

    private final class Tree {
        let identity: Identity
        var fileRevision: FileRevision?
        let children: [String: Tree]?
        init(identity: Identity, fileRevision: FileRevision? = nil, children: [String: Tree]? = nil) {
            self.identity = identity; self.fileRevision = fileRevision; self.children = children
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
        func parentStillAtOriginalPath() -> Bool {
            // A pinned descriptor can remain valid after its directory was
            // renamed. The original selected location must still lead to
            // that descriptor before any irreversible removal.
            guard let current = try? FinderDeletionTransaction.openParent(url) else { return false }
            defer { close(current) }
            var originalInfo = stat(), currentInfo = stat()
            return fstat(parent, &originalInfo) == 0 && fstat(current, &currentInfo) == 0 &&
                Identity(originalInfo) == Identity(currentInfo)
        }
        func stageNameMatches() -> Bool {
            guard let name = stageName, let id = stageIdentity else { return false }
            var info = stat(), opened = stat()
            return fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 &&
                fstat(stageFD, &opened) == 0 && Identity(info) == id && Identity(opened) == id &&
                info.st_uid == getuid() && opened.st_uid == getuid() &&
                info.st_mode & 0o777 == 0o700 && opened.st_mode & 0o777 == 0o700
        }
        var recoveryURL: URL? {
            if stageFD >= 0 {
                var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
                if fcntl(stageFD, F_GETPATH, &path) == 0, let actual = String(validatingUTF8: path), !actual.isEmpty {
                    return URL(fileURLWithPath: actual, isDirectory: true)
                }
            }
            return stageName.map { url.deletingLastPathComponent().appendingPathComponent($0, isDirectory: true) }
        }
    }

    private let targets: [Target]
    private var consumed = false
    private let executionLock = NSLock()
    public var urls: [URL] { targets.map(\.url) }

    // Darwin unlinkat takes a name, with no expected inode/generation.
    // Even a private stage cannot exclude a same-uid concurrent writer.
    public static var supportsIdentityBoundRemoval: Bool { false }

    public convenience init(selection: [URL]) throws {
        guard Self.supportsIdentityBoundRemoval else { throw Failure.unsafe }
        try self.init(fixtureSelection: selection)
    }

    internal init(fixtureSelection selection: [URL], home: URL = FileManager.default.homeDirectoryForCurrentUser) throws {
        guard getuid() != 0, geteuid() == getuid(), (1...64).contains(selection.count) else { throw Failure.unsafe }
        guard home.isFileURL, let resolvedHome = realpath(home.path, nil) else { throw Failure.unsafe }
        defer { free(resolvedHome) }
        let homePath = String(cString: resolvedHome)
        guard homePath.hasPrefix("/"), homePath != "/" else { throw Failure.unsafe }
        // Protect home and every ancestor by filesystem identity as well as
        // spelling. Case-insensitive volumes and alternate names must never
        // turn the home directory itself into an eligible deletion target.
        var protected = [Identity]()
        var ancestor = URL(fileURLWithPath: homePath, isDirectory: true)
        while true {
            var info = stat()
            guard stat(ancestor.path, &info) == 0 else { throw Failure.unsafe }
            protected.append(Identity(info))
            if ancestor.path == "/" { break }
            let parent = ancestor.deletingLastPathComponent()
            guard parent.path != ancestor.path else { throw Failure.unsafe }
            ancestor = parent
        }
        var paths = Set<Data>()
        for url in selection {
            let path = url.path
            let components = path.split(separator: "/", omittingEmptySubsequences: false)
            guard url.isFileURL, (url.host ?? "").isEmpty, url.query == nil, url.fragment == nil,
                  path.hasPrefix("/"), path != "/", !path.utf8.contains(0),
                  components.first == "", components.dropFirst().allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
                  path != homePath, path != home.path,
                  !homePath.hasPrefix(path + "/"),
                  let bytes = FinderSelectionAuthority.localPathBytes(url), paths.insert(bytes).inserted else { throw Failure.unsafe }
        }
        // A parent and descendant must not be staged or deleted separately.
        for path in paths where paths.contains(where: { $0 != path && path.starts(with: $0 + Data([47])) }) {
            throw Failure.unsafe
        }
        let pinned = try selection.map(Self.pin)
        guard pinned.allSatisfy({ !protected.contains($0.identity) }),
              pinned.indices.allSatisfy({ i in !pinned[..<i].contains { $0.identity == pinned[i].identity } }) else { throw Failure.unsafe }
        targets = pinned
    }

    public enum Failure: Error { case unsafe, changed, inaccessible }

    private static func openParent(_ url: URL) throws -> Int32 {
        let components = url.pathComponents
        guard components.count > 1, components[0] == "/",
              components.dropFirst().allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("/") })
        else { throw Failure.unsafe }
        var parent = open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { throw Failure.inaccessible }
        var transfer = false
        defer { if !transfer { close(parent) } }
        for part in components.dropFirst().dropLast() {
            let next = openat(parent, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { throw Failure.inaccessible }
            close(parent); parent = next
        }
        transfer = true
        return parent
    }

    private static func pin(_ url: URL) throws -> Target {
        guard let leaf = url.pathComponents.last else { throw Failure.unsafe }
        let parent = try openParent(url)
        var pinned: Int32 = -1
        var transfer = false
        defer { if !transfer { if pinned >= 0 { close(pinned) }; close(parent) } }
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
        guard FinderSelectionAuthority.sameFileURLs(selection, targets.map(\.url)) else { return false }
        return targets.allSatisfy { $0.matchesOriginalPath() }
    }

    private func stage(_ target: Target) -> Bool {
        // A granted Finder selection and unchanged inode do not prove that
        // the file's bytes remain unchanged after manifest scanning.
        guard target.matchesOriginalPath(), let tree = target.tree,
              Self.matches(parent: target.parent, name: target.leaf, tree: tree) else { return false }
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
              renameatx_np(target.parent, target.leaf, target.stageFD, target.leaf, UInt32(RENAME_EXCL)) == 0 else { return false }
        target.staged = true
        // Retain the original basename in the private directory, so a crash
        // leaves a manually recoverable item without an external path log.
        // Even if the source path was exchanged between check and rename,
        // nothing is deleted until the moved object matches the pinned inode.
        guard target.matches(target.stageFD, target.leaf) else { return false }
        if let before = tree.fileRevision {
            var stagedInfo = stat()
            guard fstatat(target.stageFD, target.leaf, &stagedInfo, AT_SYMLINK_NOFOLLOW) == 0,
                  Identity(stagedInfo) == tree.identity else { return false }
            let after = FileRevision(stagedInfo)
            guard before.sameDataAndMTime(as: after) else { return false }
            // The verified rename may change ctime. Subsequent validation
            // must still detect same-inode edits and metadata changes.
            tree.fileRevision = after
        }
        return true
    }

    private func recover(_ target: Target) -> URL? {
        guard let name = target.stageName else { return nil }
        if target.staged {
            // Restore only the pinned selected inode. An attacker can replace
            // a staged directory entry after the preflight: moving that
            // unrelated file to the original URL would misrepresent it as
            // the user's selected item. Leave it untouched for recovery.
            guard target.stageNameMatches(), target.matches(target.stageFD, target.leaf),
                  renameatx_np(target.stageFD, target.leaf, target.parent, target.leaf, UInt32(RENAME_EXCL)) == 0 else {
                return target.recoveryURL
            }
            target.staged = false
        }
        if target.stageNameMatches(), unlinkat(target.parent, name, AT_REMOVEDIR) == 0 {
            target.stageName = nil; return nil
        }
        return target.recoveryURL
    }

    private static func entries(_ directory: Int32, valid: () -> Bool) -> Set<String>? {
        // Use a separately opened description, rather than dup (which would
        // share the directory's read offset with later validation passes).
        let scan = openat(directory, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard scan >= 0 else { return nil }
        guard let stream = fdopendir(scan) else { close(scan); return nil }
        defer { closedir(stream) }
        var names = Set<String>()
        while true {
            // Readdir can enumerate tens of thousands of entries. Honor
            // cancellation even while scanning a single directory.
            guard valid() else { return nil }
            errno = 0
            guard let entry = readdir(stream) else { return errno == 0 && valid() ? names : nil }
            let count = Int(entry.pointee.d_namlen)
            guard count > 0, count <= Int(MAXNAMLEN) else { return nil }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: UInt8.self, capacity: Int(MAXNAMLEN) + 1) { bytes -> String? in
                    let raw = UnsafeBufferPointer(start: bytes, count: count)
                    guard bytes[count] == 0, !raw.contains(0),
                          let name = String(bytes: raw, encoding: .utf8),
                          name.utf8.elementsEqual(raw) else { return nil }
                    return name
                }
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

    private static func matches(parent: Int32, name: String, tree: Tree) -> Bool {
        var info = stat()
        guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
              Identity(info) == tree.identity else { return false }
        return tree.fileRevision == nil || FileRevision(info) == tree.fileRevision
    }

    private static func scan(parent: Int32, name: String, device: dev_t, depth: Int,
                             budget: inout Int, valid: () -> Bool) -> Tree? {
        var info = stat()
        guard valid(), depth <= 64, budget > 0,
              fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return nil }
        let id = Identity(info)
        guard id.device == device, id.owner == getuid() else { return nil }
        budget -= 1
        if id.type == S_IFREG { return Tree(identity: id, fileRevision: FileRevision(info)) }
        if id.type == S_IFLNK { return Tree(identity: id) }
        guard id.type == S_IFDIR else { return nil }
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var actual = stat()
        guard fstat(fd, &actual) == 0, Identity(actual) == id,
              let names = entries(fd, valid: valid) else { return nil }
        var children: [String: Tree] = [:]
        for child in names.sorted() {
            guard let node = scan(parent: fd, name: child, device: device, depth: depth + 1,
                                  budget: &budget, valid: valid) else { return nil }
            children[child] = node
        }
        guard entries(fd, valid: valid) == names else { return nil }
        return Tree(identity: id, children: children)
    }

    /// Preflight every staged subtree before removing any item. Detect
    /// changes since the initial manifest, not merely the root inode.
    private static func validate(parent: Int32, name: String, tree: Tree, valid: () -> Bool) -> Bool {
        guard valid(), matches(parent: parent, name: name, tree: tree) else { return false }
        guard let children = tree.children else { return true }
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var actual = stat()
        guard fstat(fd, &actual) == 0, Identity(actual) == tree.identity,
              entries(fd, valid: valid) == Set(children.keys) else { return false }
        for child in children.keys.sorted() {
            guard let node = children[child],
                  validate(parent: fd, name: child, tree: node, valid: valid) else { return false }
        }
        return entries(fd, valid: valid) == Set(children.keys)
    }

    /// Check revocation again after the final inode comparison. A callback can
    /// revoke authority or swap a fixture entry while we are walking the tree;
    /// a second identity read catches that change before the irreversible
    /// unlink. POSIX has no atomic unlink-by-inode, so we also stay within the
    /// already verified private stage and never follow links.
    private static func removeVerified(parent: Int32, name: String, tree: Tree,
                                       directory: Bool, valid: () -> Bool,
                                       beforeRemove: () -> Bool) -> Bool {
        guard valid(), matches(parent: parent, name: name, tree: tree),
              beforeRemove(), matches(parent: parent, name: name, tree: tree),
              valid() else { return false }
        return unlinkat(parent, name, directory ? AT_REMOVEDIR : 0) == 0
    }

    private static func purge(parent: Int32, name: String, tree: Tree,
                              valid: () -> Bool, beforeRemove: () -> Bool) -> Bool {
        guard valid(), matches(parent: parent, name: name, tree: tree) else { return false }
        guard let children = tree.children else {
            // unlinkat on a symlink removes the link itself, never its target.
            return removeVerified(parent: parent, name: name, tree: tree,
                                  directory: false, valid: valid, beforeRemove: beforeRemove)
        }
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var actual = stat()
        guard fstat(fd, &actual) == 0, Identity(actual) == tree.identity,
              entries(fd, valid: valid) == Set(children.keys) else { return false }
        for child in children.keys.sorted() {
            guard let node = children[child],
                  purge(parent: fd, name: child, tree: node,
                        valid: valid, beforeRemove: beforeRemove) else { return false }
        }
        guard entries(fd, valid: valid)?.isEmpty == true else { return false }
        return removeVerified(parent: parent, name: name, tree: tree,
                              directory: true, valid: valid, beforeRemove: beforeRemove)
    }

    /// Staging is reversible; purge is not. Check cancellation before every
    /// stage and every purge, restore all surviving items on failure, and
    /// never retry automatically. Recursion uses a bounded inode manifest,
    /// descriptor-relative operations, no symlink traversal or mount crossing.
    public func execute(preStageAuthorized: () -> Bool = { true },
                        prePurgeAuthorized: () -> Bool = { true },
                        stillAuthorized: () -> Bool) -> Result {
        // A transaction is strictly single-use even when called by racing
        // workers. The lock protects only admission, never filesystem work.
        executionLock.lock()
        let allowed = !consumed && getuid() != 0 && geteuid() == getuid()
        if allowed { consumed = true }
        executionLock.unlock()
        guard allowed else {
            return Result(removed: 0, completed: false, recoveryDirectories: [])
        }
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
        // Scanning a large directory may outlive the selection that initiated
        // it. Obtain fresh authority immediately before the first rename.
        guard stillAuthorized(), preStageAuthorized(), stillAuthorized(),
              targets.allSatisfy({ $0.matchesOriginalPath() }) else { return failure() }
        for target in targets {
            guard stillAuthorized(), stage(target) else { return failure() }
        }
        // Preflight the whole staged set before irreversible removal.
        guard stillAuthorized(), targets.allSatisfy({ $0.stageNameMatches() && $0.matches($0.stageFD, $0.leaf) }) else { return failure() }
        for target in targets {
            guard let tree = target.tree,
                  Self.validate(parent: target.stageFD, name: target.leaf, tree: tree, valid: stillAuthorized) else { return failure() }
        }
        // The initial Finder selection has been staged, so it is no longer
        // possible to re-query that same selection. The mandatory live
        // session/permission callback is checked immediately before the
        // irreversible phase and once more at every individual unlink.
        guard stillAuthorized(), prePurgeAuthorized(), stillAuthorized(),
              targets.allSatisfy({
                  $0.parentStillAtOriginalPath() && $0.stageNameMatches() &&
                  $0.matches($0.stageFD, $0.leaf)
              }) else { return failure() }
        for target in targets {
            guard stillAuthorized(), target.parentStillAtOriginalPath(),
                  target.stageNameMatches(), target.matches(target.stageFD, target.leaf), let tree = target.tree,
                  Self.purge(parent: target.stageFD, name: target.leaf, tree: tree,
                             valid: stillAuthorized, beforeRemove: {
                      // There is no Finder selection to re-read once it has
                      // been staged. Bind each irreversible unlink to the
                      // original parent and private stage inode/mode instead.
                      stillAuthorized() && target.parentStillAtOriginalPath() &&
                          target.stageNameMatches()
                  }) else { return failure() }
            target.staged = false
            removed += 1
        }
        let recovery = targets.compactMap(recover)
        return Result(removed: removed, completed: recovery.isEmpty, recoveryDirectories: recovery)
    }
}
