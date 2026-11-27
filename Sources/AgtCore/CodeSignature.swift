import Foundation
import Security

public enum CodeSignature {
    /// Nom commun du certificat qui signe le processus courant ; « ad hoc » ou nil si non signé.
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
            return (cn as String?) ?? "certificat sans nom"
        }
        if dict[kSecCodeInfoIdentifier as String] != nil { return "ad hoc" }
        return nil
    }
}
