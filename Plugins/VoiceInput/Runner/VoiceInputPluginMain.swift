import AppKit
import Darwin
import ExtensionTransport
import Foundation
import PluginSDK

/// 入口：形态镜像 MacTool 内置插件的 NativeFeatureProcess 精简版，另有两处插件特有处理：
/// 1. SIGPIPE 忽略：对端异常关闭管道时不让进程被信号杀死（实测出现过）。
/// 2. stdio fd 备份：入口 dup 0/1 号 fd 给 RPC 通道，其后业务侧的任何 stdio
///    重定向（Log 的日志落盘）都改不到备份 fd。业务日志本身已全量改道 stderr。
/// TCC 归属说明见文件末尾。
/// `--print-manifest` 必须最先短路：走真实 stdout 一次性输出后退出。
@main
enum VoiceInputPluginMain {
    @MainActor
    static func main() {
        if CommandLine.arguments.contains("--print-manifest") {
            guard let manifest = try? VoiceInputCatalog.manifest() else { exit(2) }
            FileHandle.standardOutput.write(Data(StrictJSON.encode(manifest.jsonRepresentation)))
            return
        }

        signal(SIGPIPE, SIG_IGN)

        guard let manifest = try? VoiceInputCatalog.manifest() else { exit(2) }
        let descriptor = ExternalPluginDescriptor(
            identity: PluginIdentity(pluginID: manifest.id, pluginVersion: manifest.version),
            supportedFeatures: ["typedCommands", "nativeWindows"],
            declaredCommandIDs: manifest.contributions.commands.map(\.id))

        let rpcInFD = dup(STDIN_FILENO)
        let rpcOutFD = dup(STDOUT_FILENO)
        guard rpcInFD >= 0, rpcOutFD >= 0 else { exit(2) }

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        let entry = ExternalPluginProcessEntry(
            descriptor: descriptor,
            inputHandle: FileHandle(fileDescriptor: rpcInFD, closeOnDealloc: true),
            outputHandle: FileHandle(fileDescriptor: rpcOutFD, closeOnDealloc: true),
            makeInstance: {
                let plugin = VoiceInputInstance()
                return ExternalPluginInstance(module: plugin, plugin: plugin)
            })
        Task {
            await entry.run()
            app.terminate(nil)
        }
        app.run()
    }

}

/// TCC 归属说明（阶段二实测定性）：宿主以 Foundation.Process 直接 exec 入口时，
/// 内核按 responsible process（宿主）定性插件的 TCC，插件自身的
/// NSBluetoothAlwaysUsageDescription 不被采用，宿主 Info.plist 缺键时首次蓝牙
/// 访问即被 SIGKILL（崩溃报告 namespace=TCC）。实测插件侧自 exec 不改变定性，
/// 故根治落在宿主本体：在 MacTool target 的 Info.plist 统一声明蓝牙用途
/// （见宿主仓库 project.yml）。插件侧保持标准 stdio 入口形态。
