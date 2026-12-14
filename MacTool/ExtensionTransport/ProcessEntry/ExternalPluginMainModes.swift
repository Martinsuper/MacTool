//
// ExternalPluginMainModes.swift
// MacTool 插件平台 · ExtensionTransport 模块 · ProcessEntry
//
// 插件 main 的公共模式助手（审计结论：--print-manifest 短路与 SIGPIPE
// 处理原先在 PassVault/VoiceInput 的 main 里各手写一份）：
// - printManifestIfRequested：参数含 --print-manifest 时，由提供的
//   清单构造器生成清单并一次性写到 stdout；三态返回供 main 决策
//   （未请求 / 已输出 / 构造失败），不擅自退出进程；
// - ignoreSIGPIPE：对端异常关闭管道时不让进程被 SIGPIPE 杀死
//   （VoiceInput 实测教训），宿主协议与 MCP 两种 stdio 模式共用。
//

import Darwin
import Foundation
import PluginSDK

/// `--print-manifest` 短路的结果三态。
public enum PrintManifestOutcome: Equatable, Sendable {
    /// 参数未包含 --print-manifest，正常继续启动。
    case notRequested
    /// 已生成清单并写入输出。
    case printed
    /// 清单构造抛错（调用方应以退出码 2 结束，与各插件既有约定一致）。
    case failed
}

/// 插件 main 的公共模式助手。
public enum ExternalPluginMainModes {
    /// 若启动参数包含 --print-manifest（默认名），生成清单 JSON 并
    /// 经 write 回调一次性输出（默认写真实 stdout；stdout 在此分支
    /// 只允许清单字节）。清单构造失败返回 `.failed` 且不输出。
    public static func printManifestIfRequested(
        arguments: [String],
        argument: String = "--print-manifest",
        makeManifest: () throws -> PluginManifest,
        write: (Data) -> Void = { data in
            try? FileHandle.standardOutput.write(contentsOf: data)
        }
    ) -> PrintManifestOutcome {
        guard arguments.contains(argument) else { return .notRequested }
        guard let manifest = try? makeManifest() else { return .failed }
        write(Data(StrictJSON.encode(manifest.jsonRepresentation)))
        return .printed
    }

    /// 忽略 SIGPIPE：管道对端消失时由写入方自行处理错误，
    /// 而不是被信号直接终止进程（实测：宿主异常关闭时曾误杀插件进程）。
    public static func ignoreSIGPIPE() {
        signal(SIGPIPE, SIG_IGN)
    }
}
