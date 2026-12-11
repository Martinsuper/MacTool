#!/usr/bin/env swift
// 生成插件发布者 Ed25519 签名密钥对（一次性）。
//
// 用法：swift Scripts/generate-plugin-signing-key.swift
// 输出：
//   MACTOOL_PLUGIN_SIGNING_KEY_HEX  私钥种子（32 字节）——仅存仓库
//     Secrets（production 环境或本地环境变量），绝不入库、不进日志。
//   MACTOOL_PLUGIN_PUBLIC_KEY_HEX   原始公钥（32 字节）——构建宿主时
//     经 MACTOOL_PLUGIN_PUBLIC_KEY_HEX 构建设置注入 Info.plist，宿主
//     据此强制 release 模式验签；打包插件时工具经前者签名。
// 轮换密钥 = 重新生成并同步更新两处；旧签名包在轮换后将被拒绝。

import CryptoKit
import Foundation

let privateKey = Curve25519.Signing.PrivateKey()
let seedHex = privateKey.rawRepresentation.withUnsafeBytes { bytes in
    bytes.map { String(format: "%02x", $0) }.joined()
}

let publicHex = privateKey.publicKey.rawRepresentation.withUnsafeBytes { bytes in
    bytes.map { String(format: "%02x", $0) }.joined()
}

print("MACTOOL_PLUGIN_SIGNING_KEY_HEX=\(seedHex)")
print("MACTOOL_PLUGIN_PUBLIC_KEY_HEX=\(publicHex)")
