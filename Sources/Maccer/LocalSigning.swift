import Foundation
import Security
import CryptoKit
import MaccerCore

/// Opt-in local signing: users first sign their installed copy with a dedicated
/// certificate from their own login keychain. Never creates or exports keys,
/// changes trust settings, grants TCC access, or signs unrelated applications.
enum LocalSigning {
    static let certificateName = "Maccer Local Signing"
    private static let preferenceKey = "rememberedLocalSigningFingerprint"

    // Record only a validated, already opted-in installed identity. A manual
    // replacement with an ad-hoc release must not silently discard this pin.
    static func rememberInstalledIdentity(_ url: URL) {
        if let value = try? fingerprint(url) {
            UserDefaults.standard.set(value, forKey: preferenceKey)
        }
    }

    static var rememberedFingerprint: String? {
        guard let value = UserDefaults.standard.string(forKey: preferenceKey),
              value.utf8.count == 40,
              value.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) }) else { return nil }
        return value
    }

    static func forgetRememberedIdentity() {
        UserDefaults.standard.removeObject(forKey: preferenceKey)
    }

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

    /// A previously pinned local identity can be restored after a manual
    /// ad-hoc install. Its certificate is the anchor, not the old cdhash.
    static func verifyRestoration(replacement: URL, fingerprint: String) throws {
        guard try self.fingerprint(replacement) == fingerprint else {
            throw RuleError.invalid("The replacement does not match the remembered Maccer signing identity.")
        }
        let code = try staticCode(replacement)
        var requirement: SecRequirement?
        let expression = "identifier \"com.websterwh.maccer\" and certificate leaf = H\"\(fingerprint.lowercased())\""
        guard SecRequirementCreateWithString(expression as CFString, SecCSFlags(), &requirement) == errSecSuccess,
              let requirement, SecStaticCodeCheckValidity(code, SecCSFlags(), requirement) == errSecSuccess else {
            throw RuleError.invalid("Could not verify the restored Maccer signing requirement.")
        }
    }
}
