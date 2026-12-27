import Foundation
import Security

enum CodeIdentitySupport {
    static var summary: String {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return "无法读取当前代码身份" }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else {
            return "无法读取当前静态代码身份"
        }
        var raw: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &raw) == errSecSuccess,
            let info = raw as? [String: Any] else { return "无法读取当前签名" }
        let identifier = info[kSecCodeInfoIdentifier as String] as? String ?? "未知标识"
        let team = info[kSecCodeInfoTeamIdentifier as String] as? String ?? "无证书团队"
        return "\(identifier) · Team \(team)"
    }
}
