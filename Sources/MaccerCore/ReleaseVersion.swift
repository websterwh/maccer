import Foundation

public struct ReleaseVersion: Comparable, Equatable {
    public let components: [Int]
    public init?(_ value: String) {
        let version = value.hasPrefix("v") ? String(value.dropFirst()) : value
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }),
              parts.compactMap({ Int($0) }).count == 3 else { return nil }
        components = parts.compactMap { Int($0) }
    }
    public static func < (lhs: ReleaseVersion, rhs: ReleaseVersion) -> Bool {
        lhs.components.lexicographicallyPrecedes(rhs.components)
    }
}


extension ReleaseVersion {
    /// An ephemeral URLSession does not bypass intermediate HTTP caches.
    /// Use a fresh query on the lookup URL, never on a release asset.
    public static func githubLatestURL(repository: String, nonce: UUID = UUID()) -> URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "github.com"
        components.path = "/\(repository)/releases/latest"
        components.queryItems = [URLQueryItem(name: "maccer_check", value: nonce.uuidString)]
        return components.url!
    }

    /// Only accept an exact stable tag URL on the expected public repository.
    public static func githubReleaseTag(_ url: URL, repository: String) -> String? {
        guard url.scheme == "https", url.host == "github.com",
              url.user == nil, url.password == nil, url.port == nil,
              url.query == nil, url.fragment == nil else { return nil }
        let prefix = "/\(repository)/releases/tag/"
        guard url.path.hasPrefix(prefix) else { return nil }
        let tag = String(url.path.dropFirst(prefix.count))
        guard tag.hasPrefix("v"), ReleaseVersion(tag) != nil else { return nil }
        return tag
    }
}
