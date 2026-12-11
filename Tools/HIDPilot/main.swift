import Foundation
import Darwin

private final class Pilot {
    var engine: HIDKeyboardEngine
    init(rules: [RemapRule]) { engine = HIDKeyboardEngine(rules: rules) }
}

private let args = CommandLine.arguments
if args.count == 2 && args[1] == "--list" {
    exit(maccer_hid_list())
}
guard args.count == 4, args[1] == "--pilot", let id = UInt64(args[2]), id != 0 else {
    fputs("Usage: MaccerHIDPilot --list OR --pilot <registry-id> <Maccer rules.json>\n", stderr)
    exit(2)
}
guard geteuid() == 0 else {
    fputs("The hardware pilot requires explicit administrator authorization. No input was opened.\n", stderr)
    exit(3)
}
do {
    let url = URL(fileURLWithPath: args[3])
    let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
    guard values.isRegularFile == true, let size = values.fileSize, size <= 8 * 1024 * 1024 else {
        throw RuleError.invalid("Rules must be a regular file smaller than 8 MiB")
    }
    let rules = try RuleImporter.decode(Data(contentsOf: url))
    guard rules.warnings.isEmpty else { throw RuleError.invalid("Rule file contains unsupported or invalid entries") }
    let pilot = Pilot(rules: rules.rules)
    let result = maccer_hid_run(id, Unmanaged.passUnretained(pilot).toOpaque()) { context, usage, down, bundle, path, capsLock in
        guard let context else { return }
        let p = Unmanaged<Pilot>.fromOpaque(context).takeUnretainedValue()
        let app = bundle.map { HIDApplicationContext(bundle: String(cString: $0), path: path.map { String(cString: $0) } ?? "", capsLock: capsLock) }
        let reports = p.engine.process(usage: usage, down: down, context: app)
        if p.engine.capacityExceeded { maccer_hid_abort(); return }
        for report in reports {
            let ok = report.keys.withUnsafeBufferPointer { maccer_hid_post(report.modifiers, $0.baseAddress, $0.count) }
            if !ok { break }
        }
    }
    withExtendedLifetime(pilot) {}
    exit(result)
} catch {
    // Do not print configuration contents, key state or input data.
    fputs("Could not load a valid native rule file. No input was opened.\n", stderr)
    exit(2)
}
