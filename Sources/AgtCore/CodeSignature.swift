import Foundation
import Security

public enum CodeSignature {
    /// Common name of the certificate signing the current process; "ad hoc" or nil if unsigned.
    public static func currentSigner() -> String? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any] else { return nil }
        if let certs = dict[kSecCodeInfoCertificates as String] as? [SecCertificate], let leaf = certs.first {
            var cn: CFString?
            SecCertificateCopyCommonName(leaf, &cn)
            return (cn as String?) ?? L("unnamed certificate")
        }
        if dict[kSecCodeInfoIdentifier as String] != nil { return "ad hoc" }
        return nil
    }
}
