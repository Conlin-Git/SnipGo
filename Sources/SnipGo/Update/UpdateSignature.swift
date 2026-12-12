import CryptoKit
import Foundation
import Security

/// Sparkle sign_update -p 生成的 Ed25519 签名随同名 .sig 附件发布。
/// 只信任当前应用内置的公钥，解压或挂载之前必须通过校验。
enum UpdateSignature {
    struct Invalid: LocalizedError {
        var errorDescription: String? { "更新包签名缺失或校验失败，已停止安装。" }
    }

    static func verify(_ file: URL, from archive: URL) async throws {
        guard archive.scheme == "https",
              let key = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String else {
            throw Invalid()
        }
        let url = archive.appendingPathExtension("sig")
        let (data, response) = try await URLSession.shared.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200, data.count <= 128,
              let text = String(data: data, encoding: .utf8) else { throw Invalid() }
        try verify(Data(contentsOf: file, options: .mappedIfSafe), signature: text, publicKey: key)
    }

    static func verify(_ data: Data, signature: String, publicKey: String) throws {
        guard let raw = Data(base64Encoded: publicKey),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: raw),
              let sig = Data(base64Encoded: signature.trimmingCharacters(in: .whitespacesAndNewlines)),
              sig.count == 64, key.isValidSignature(sig, for: data) else { throw Invalid() }
    }

    struct IdentityChanged: LocalizedError {
        var errorDescription: String? { "新旧应用的代码签名身份不兼容。为保留系统授权，已停止自动替换。" }
    }

    /// 两个构建必须互相满足对方的指定要求，不能只检查签名是否完整。
    static func verifyIdentity(of incoming: URL, replacing installed: URL = Bundle.main.bundleURL) throws {
        let flags = SecCSFlags()
        func code(_ url: URL) throws -> SecStaticCode {
            var result: SecStaticCode?
            guard SecStaticCodeCreateWithPath(url as CFURL, flags, &result) == errSecSuccess,
                  let result else { throw IdentityChanged() }
            return result
        }
        let old = try code(installed)
        let new = try code(incoming)
        for (source, target) in [(old, new), (new, old)] {
            var requirement: SecRequirement?
            guard SecCodeCopyDesignatedRequirement(source, flags, &requirement) == errSecSuccess,
                  let requirement,
                  SecStaticCodeCheckValidity(target, flags, requirement) == errSecSuccess else {
                throw IdentityChanged()
            }
        }
    }
}
