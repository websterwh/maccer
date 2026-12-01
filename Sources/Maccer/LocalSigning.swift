import Foundation
import Security
import CryptoKit
import MaccerCore

/// Opt-in local signing: users first sign their installed copy with a dedicated
/// certificate from their own login keychain. Never creates or exports keys,
/// changes trust settings, grants TCC access, or signs unrelated applications.
enum LocalSigning {
    static let certificateName = "Maccer Local Signing"

    private static func staticCode(_ url: URL) throws -> SecStaticCode {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, SecCSFlags(), &code) == errSecSuccess,
              let code, SecStaticCodeCheckValidity(code, SecCSFlags(), nil) == errSecSuccess else {
            throw RuleError.invalid("The app's installed code signature could not be validated.")
        }
        return code
    }

    /// Nil means the app has no dedicated local signing certificate.
    static func fingerprint(_ url: URL) throws -> String? {
        let code = try staticCode(url)
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let info = information as? [String: Any] else {
            throw RuleError.invalid("Unable to inspect the app's signing certificate.")
        }
        guard let certificates = info[kSecCodeInfoCertificates as String] as? [SecCertificate],
              certificates.count == 1, let leaf = certificates.first,
              SecCertificateCopySubjectSummary(leaf) as String? == certificateName else { return nil }
        return Insecure.SHA1.hash(data: SecCertificateCopyData(leaf) as Data)
            .map { String(format: "%02X", $0) }.joined()
    }

    static func verifyContinuity(previous: URL, replacement: URL, fingerprint: String) throws {
        guard try self.fingerprint(replacement) == fingerprint else {
            throw RuleError.invalid("The update is not signed with the installed Maccer local certificate.")
        }
        let old = try staticCode(previous)
        let new = try staticCode(replacement)
        var oldRequirement: SecRequirement?
        var newRequirement: SecRequirement?
        guard SecCodeCopyDesignatedRequirement(old, SecCSFlags(), &oldRequirement) == errSecSuccess,
              SecCodeCopyDesignatedRequirement(new, SecCSFlags(), &newRequirement) == errSecSuccess,
              let oldRequirement, let newRequirement,
              SecStaticCodeCheckValidity(new, SecCSFlags(), oldRequirement) == errSecSuccess,
              SecStaticCodeCheckValidity(old, SecCSFlags(), newRequirement) == errSecSuccess else {
            throw RuleError.invalid("The update does not preserve Maccer's designated signing requirement. Existing app was retained.")
        }
        // Mutual satisfaction plus the exact leaf certificate prevents
        // an ad-hoc fallback or a silent change to a different local identity.
    }
}
