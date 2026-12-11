//
// MacToolPluginToolMain.swift
// MacTool 插件平台 · MacToolPluginTool（纯命令行入口，无窗口、无 AppKit）
//
// T36 工具二进制入口：仅薄封装 PackageToolCore。
// - 签名面：环境变量 MACTOOL_PLUGIN_SIGNING_KEY_HEX（32 字节 Ed25519
//   私钥种子十六进制）注入时以真实 Ed25519 签名打包；未注入写出未签名
//   完整性清单。MACTOOL_PLUGIN_PUBLIC_KEY_HEX 注入时 verify 走真实验签，
//   未注入保持恒拒绝诊断。密钥生成见 Scripts/generate-plugin-signing-key.swift。
// - 成功摘要写 stdout 并以 0 退出；结构化错误写 stderr 并以非零退出；
//   未预期错误仅输出固定类别文案（不回显底层错误描述中的任何路径）。

import Foundation
import PluginKernel

@main
struct MacToolPluginToolMain {
    static func main() {
        let environment = ProcessInfo.processInfo.environment
        let signer: PackageToolSigner
        if let seedHex = environment["MACTOOL_PLUGIN_SIGNING_KEY_HEX"],
           let seed = PackageSigning.decodingHex(seedHex),
           let configuredSigner = PackageSigning.signer(seed: seed) {
            signer = configuredSigner
        } else {
            signer = { _ in nil }
        }
        let verifier: any PackageSignatureVerifier
        if let keyHex = environment["MACTOOL_PLUGIN_PUBLIC_KEY_HEX"],
           let keyData = PackageSigning.decodingHex(keyHex),
           let configuredVerifier = PackageSigning.verifier(publicKeyRaw: keyData) {
            verifier = configuredVerifier
        } else {
            verifier = UnconfiguredPackageSignatureVerifier()
        }
        let tool = PackageTool(signer: signer, signatureVerifier: verifier)
        do {
            let summary = try tool.run(arguments: Array(CommandLine.arguments.dropFirst()))
            print(summary)
        } catch let error as PackageToolError {
            FileHandle.standardError.write(Data("error: \(error)\n".utf8))
            exit(1)
        } catch {
            FileHandle.standardError.write(Data("error: [ioFailed] 工具内部错误\n".utf8))
            exit(1)
        }
    }
}
