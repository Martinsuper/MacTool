// \
// PackageSigning.swift
// MacTool 插件平台 · PluginKernel · 包发布者签名（Ed25519 真实实现）
//
// 算法：Ed25519（CryptoKit Curve25519.Signing）。私钥种子 32 字节仅由
// 打包方持有（工具经环境变量注入），公钥以十六进制进入宿主 Info.plist
// （MacToolPluginPublicKey），验签在宿主进程内完成。未注入公钥的宿主
// 构建保持 development 模式（未签名包只记诊断）；注入后强制 release
// 模式，未签名/验签失败的包一律拒绝安装与激活。

import CryptoKit
import Foundation

/// Ed25519 发布者签名工具（打包侧）与验证器（宿主侧）共用入口。
public enum PackageSigning {
    /// 签名算法标识（写入完整性清单的 publisherSignature.algorithm）。
    public static let algorithm = "ed25519"

    /// 由 32 字节私钥种子构造签名闭包；种子非法返回 nil（调用方降级未签名）。
    public static func signer(seed: Data) -> (@Sendable (Data) -> PackagePublisherSignature?)? {
        guard let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed) else { return nil }
        return { bytes in
            guard let signature = try? key.signature(for: bytes) else { return nil }
            return PackagePublisherSignature(
                algorithm: PackageSigning.algorithm,
                signature: signature
            )
        }
    }

    /// 由原始公钥字节（32 字节）构造验签器；字节非法返回 nil。
    public static func verifier(publicKeyRaw: Data) -> (any PackageSignatureVerifier)? {
        guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKeyRaw) else {
            return nil
        }
        return Ed25519PackageSignatureVerifier(publicKey: key)
    }

    /// 十六进制字符串解码（忽略空白与 0x 前缀）；非法返回 nil。
    public static func decodingHex(_ string: String) -> Data? {
        var hex = string.trimmingCharacters(in: .whitespacesAndNewlines)
        if hex.hasPrefix("0x") || hex.hasPrefix("0X") { hex = String(hex.dropFirst(2)) }
        guard !hex.isEmpty, hex.count % 2 == 0 else { return nil }
        var data = Data()
        data.reserveCapacity(hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        return data
    }
}

/// Ed25519 验签器：算法不符、签名长度非法或验签不过均结构化失败。
public struct Ed25519PackageSignatureVerifier: PackageSignatureVerifier {
    /// 宿主信任的发布者公钥。
    public let publicKey: Curve25519.Signing.PublicKey

    /// 公开构造。
    public init(publicKey: Curve25519.Signing.PublicKey) {
        self.publicKey = publicKey
    }

    public func verifyPackageSignature(
        _ signature: PackagePublisherSignature,
        signedBytes: Data
    ) -> PackageSignatureVerificationResult {
        guard signature.algorithm == PackageSigning.algorithm else {
            return .invalid(algorithm: signature.algorithm, reason: "不支持的签名算法")
        }
        guard publicKey.isValidSignature(signature.signature, for: signedBytes) else {
            return .invalid(algorithm: signature.algorithm, reason: "发布者签名验证失败")
        }
        return .valid(algorithm: PackageSigning.algorithm)
    }
}
