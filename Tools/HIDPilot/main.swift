import Foundation
import Darwin

private final class Pilot {
    var engine: HIDKeyboardEngine
    init(rules: [RemapRule]) { engine = HIDKeyboardEngine(rules: rules) }
}

private func loadRules(_ path: String, owner: uid_t) throws -> [RemapRule] {
    // The approved helper may run as root. Never follow a rules-file
    // symlink, block opening a FIFO, or read an unbounded/special file.
    let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
    guard fd >= 0 else { throw RuleError.invalid("Cannot open rules") }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    var info = stat()
    let limit = 8 * 1024 * 1024
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
          info.st_uid == owner, info.st_nlink == 1,
          info.st_size >= 0, info.st_size <= limit else {
        throw RuleError.invalid("Rules must be a regular, user-owned file")
    }
    var data = Data()
    while data.count <= limit {
        let count = min(64 * 1024, limit + 1 - data.count)
        guard let chunk = try handle.read(upToCount: count), !chunk.isEmpty else { break }
        data.append(chunk)
    }
    guard data.count <= limit else { throw RuleError.invalid("Rules too large") }
    let result = try RuleImporter.decode(data)
    guard result.warnings.isEmpty else { throw RuleError.invalid("Invalid rules") }
    return result.rules
}

private let args = CommandLine.arguments
if args.count == 2 && args[1] == "--list" {
    exit(maccer_hid_list())
}
if args.count == 3 && args[1] == "--check-rules" {
    do {
        let rules = try loadRules(args[2], owner: getuid()).filter(\.enabled)
        let supported = rules.filter(HIDKeyboardEngine.supports).count
        print("Enabled rules: \(rules.count); structurally supported: \(supported); not supported: \(rules.count - supported)")
        print("Structural compatibility only. No input devices opened and no actions executed.")
        exit(0)
    } catch {
        fputs("Could not load a valid native rule file.\n", stderr)
        exit(2)
    }
}

private let ids = args.count == 4 ? args[2].split(separator: ",", omittingEmptySubsequences: false).compactMap { UInt64($0) } : []
guard args.count == 4, args[1] == "--pilot", (1...4).contains(ids.count),
      ids.count == args[2].split(separator: ",", omittingEmptySubsequences: false).count,
      ids.allSatisfy({ $0 != 0 }), Set(ids).count == ids.count else {
    fputs("Usage: MaccerHIDPilot --list OR --check-rules <rules.json> OR --pilot <registry-id[,registry-id...]> <rules.json>\n", stderr)
    exit(2)
}
guard geteuid() == 0,
      let rawOwner = ProcessInfo.processInfo.environment["SUDO_UID"],
      let owner = uid_t(rawOwner), owner != 0 else {
    fputs("The hardware pilot requires explicit administrator authorization. No input was opened.\n", stderr)
    exit(3)
}
do {
    let rules = try loadRules(args[3], owner: owner)
    let pilot = Pilot(rules: rules)
    let result = ids.withUnsafeBufferPointer { selected in
        maccer_hid_run(selected.baseAddress, selected.count, Unmanaged.passUnretained(pilot).toOpaque()) { context, device, usage, down, bundle, path, capsLock in
            guard let context else { maccer_hid_abort(); return }
            let p = Unmanaged<Pilot>.fromOpaque(context).takeUnretainedValue()
            let app = bundle.map { HIDApplicationContext(bundle: String(cString: $0), path: path.map { String(cString: $0) } ?? "", capsLock: capsLock) }
            let reports = p.engine.process(usage: usage, down: down, context: app, device: device)
            if p.engine.capacityExceeded { maccer_hid_abort(); return }
            for report in reports {
                let ok = report.keys.withUnsafeBufferPointer { maccer_hid_post(report.modifiers, $0.baseAddress, $0.count) }
                if !ok { break }
            }
        }
    }
    withExtendedLifetime(pilot) {}
    exit(result)
} catch {
    // Do not print configuration contents, key state or input data.
    fputs("Could not load a valid native rule file. No input was opened.\n", stderr)
    exit(2)
}
