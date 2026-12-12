import AppKit
import ApplicationServices
import Carbon
import CoreGraphics
import Darwin
import Foundation
import MaccerCore
import MaccerUserActions

/// Both backends use the same GUI-only selection and filesystem transaction.
/// Neither accepts path arguments from the keyboard helper or invokes the
/// original newline-delimited permanent deletion shell command.
enum GuardedFinderAction {
    static let admission = ActionAdmission()
    struct Prepared {
        let snapshot: FinderSelectionAuthority.Snapshot
        let transaction: FinderDeletionTransaction
    }
    static func prepare(processID: pid_t, deadline: TimeInterval) -> Prepared? {
        guard FinderDeletionTransaction.supportsIdentityBoundRemoval,
              let first = FinderSelectionAuthority.capture(processID: processID, deadline: deadline),
              let transaction = try? FinderDeletionTransaction(selection: first.urls),
              transaction.stillMatchesSelection(first.urls),
              ProcessInfo.processInfo.systemUptime < deadline else { return nil }
        return Prepared(snapshot: first, transaction: transaction)
    }

    static func execute(_ prepared: Prepared, startDeadline: TimeInterval,
                        sessionAuthorized: () -> Bool = { true },
                        authorized: () -> Bool) {
        let first = prepared.snapshot
        let transaction = prepared.transaction
        let pid = first.processID
        func current() -> Bool {
            authorized() && sessionAuthorized() && !IsSecureEventInputEnabled() && AXIsProcessTrusted() &&
                CGPreflightListenEventAccess() && CGPreflightPostEventAccess() &&
                FinderSelectionAuthority.automationStatus() == 0 &&
                NSWorkspace.shared.frontmostApplication?.processIdentifier == pid &&
                !IsSecureEventInputEnabled() && authorized()
        }
        guard current(), ProcessInfo.processInfo.systemUptime < startDeadline,
              let latest = FinderSelectionAuthority.capture(processID: pid, deadline: startDeadline),
              first.matches(latest), transaction.stillMatchesSelection(latest.urls),
              current(), ProcessInfo.processInfo.systemUptime < startDeadline else { return }
        let operationDeadline = ProcessInfo.processInfo.systemUptime + 2
        var lastCheck: TimeInterval = -.infinity
        var allowed = false
        let result = transaction.execute(preStageAuthorized: {
            let freshDeadline = min(operationDeadline, ProcessInfo.processInfo.systemUptime + HIDActionSocket.timeout)
            guard current(), let fresh = FinderSelectionAuthority.capture(processID: pid, deadline: freshDeadline),
                  latest.matches(fresh), transaction.stillMatchesSelection(fresh.urls) else { return false }
            return current() && ProcessInfo.processInfo.systemUptime < freshDeadline
        }, prePurgeAuthorized: {
            // The original selected URLs no longer exist after staging.
            // Reauthorize the live GUI session/permission and foreground
            // immediately before irreversible removal, without reusing
            // the traversal's amortized permission check.
            allowed = current()
            lastCheck = ProcessInfo.processInfo.systemUptime
            return allowed && lastCheck < operationDeadline
        }) {
            let now = ProcessInfo.processInfo.systemUptime
            guard authorized(), now < operationDeadline else { return false }
            if now - lastCheck >= 0.020 {
                lastCheck = now
                allowed = current()
            }
            return allowed && authorized() && ProcessInfo.processInfo.systemUptime < operationDeadline
        }
        if !result.recoveryDirectories.isEmpty {
            DispatchQueue.main.async {
                let alert = NSAlert()
                alert.messageText = "Finder deletion stopped"
                alert.informativeText = "Some surviving items could not be restored to their original names. Recover them from:\n" +
                    result.recoveryDirectories.map(\.path).joined(separator: "\n")
                alert.runModal()
            }
        }
    }
}

final class NativeFinderAction {
    private let owner = UUID()
    private let reader = BoundedFreshQuery<GuardedFinderAction.Prepared>(
        label: "com.websterwh.maccer.native-finder-selection", maximumWait: 0.055)
    private let queue = DispatchQueue(label: "com.websterwh.maccer.native-finder-action", qos: .userInitiated)

    func prepare(processID: pid_t, deadline: TimeInterval) -> GuardedFinderAction.Prepared? {
        reader.read(deadline: deadline) { limit in
            GuardedFinderAction.prepare(processID: processID, deadline: limit)
        }
    }

    func submit(_ prepared: GuardedFinderAction.Prepared, startedAt: TimeInterval) {
        let admission = GuardedFinderAction.admission
        guard let id = admission.begin(owner: owner) else { return }
        let deadline = startedAt + 0.160
        queue.async { [admission] in
            defer { admission.finish(id) }
            GuardedFinderAction.execute(prepared, startDeadline: deadline) { admission.isCurrent(id) }
        }
    }
    func cancel() { GuardedFinderAction.admission.cancel(owner: owner) }
}
