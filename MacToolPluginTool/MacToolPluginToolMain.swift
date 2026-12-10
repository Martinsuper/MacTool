//
// MacToolPluginToolMain.swift
// MacTool 插件平台 · MacToolPluginTool（纯命令行入口，无窗口、无 AppKit）
//
// T36 工具二进制入口：仅薄封装 PackageToolCore。
// - 默认装配诚实签名面：未签名闭包（package 写出未签名完整性清单）与
//   未配置验签器（签名存在时验证失败并明确诊断），绝不冒充真实签名；
// - 成功摘要写 stdout 并以 0 退出；结构化错误写 stderr 并以非零退出；
//   未预期错误仅输出固定类别文案（不回显底层错误描述中的任何路径）。

import Foundation

@main
struct MacToolPluginToolMain {
    static func main() {
        let tool = PackageTool()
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
