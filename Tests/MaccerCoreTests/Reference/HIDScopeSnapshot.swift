// Test-only reference model. Never linked into Maccer.
#if SWIFT_PACKAGE
@testable import MaccerCore
#endif
import Foundation

/// Exact immutable application scope authorized for the bounded HID session.
/// Use this canonical representation across the normal app and root helper:
/// an ordinary user-edited or reordered JSON argument cannot silently expand
/// the set of applications where an input action is eligible to run.
public enum HIDScopeSnapshot {
    public static let maxBytes = 8 * 1024

    private struct Document: Codable {
        let identifiers: [String]
        let systemWide: Bool
    }

    public enum Invalid: Error { case encoding }

    public static func encode(_ scope: ApplicationScope) throws -> Data {
        let ids = scope.identifiers.sorted()
        // Bundle identifiers supplied by the OS are small. Cap the entire
        // immutable representation to prevent oversized command arguments.
        guard ids.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 255 }) else { throw Invalid.encoding }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(Document(identifiers: ids, systemWide: scope.systemWide))
        guard !data.isEmpty, data.count <= maxBytes else { throw Invalid.encoding }
        return data
    }

    public static func decode(_ data: Data) throws -> ApplicationScope {
        guard !data.isEmpty, data.count <= maxBytes else { throw Invalid.encoding }
        let decoded = try JSONDecoder().decode(Document.self, from: data)
        guard decoded.identifiers == decoded.identifiers.sorted(),
              Set(decoded.identifiers).count == decoded.identifiers.count else { throw Invalid.encoding }
        let scope = ApplicationScope(systemWide: decoded.systemWide,
                                     identifiers: Set(decoded.identifiers))
        guard try encode(scope) == data else { throw Invalid.encoding }
        return scope
    }
}
