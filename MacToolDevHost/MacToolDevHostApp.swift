//
// MacToolDevHostApp.swift
// MacToolDevHost · 独立开发宿主应用入口（T35）
//
// 最小可构建的菜单栏形态开发宿主（LSUIElement 由生成式 Info.plist
// 声明，见 project.yml）：
// - 以开发命名空间派生偏好域与数据目录（一切路径经注入基目录）；
// - 装配空 PluginCatalog、指向开发数据目录的 PluginManagementStore
//   （文件后端）与空能力后端注册表；不装配任何真实系统能力后端，
//   默认仅假系统能力面（见 DevelopmentProfile 的显式声明）；
// - 启动后仅输出就绪诊断（含 profile 名称与数据目录名，不含路径、
//   凭据类信息）；无业务窗口，界面归 T39。
// 不导入生产 MacTool 应用的 App/Shared/Features 源目录。
//

import AppKit
import Foundation
import PlatformServices
import PluginKernel
import PluginSDK

/// 开发宿主装配结果：仅持有组装对象与就绪诊断文本。
struct DevHostAssembly {
    /// 当前开发 profile。
    let profile: DevelopmentProfile
    /// 由注入基目录派生的开发数据目录（文件后端落盘目录）。
    let dataDirectoryURL: URL
    /// 空插件描述目录（无业务插件注册）。
    let catalog: PluginCatalog
    /// 指向开发数据目录的插件管理存储（文件后端）。
    let managementStore: PluginManagementStore
    /// 能力后端注册表：刻意为空，不注册任何真实系统能力后端。
    let capabilityRegistry: CapabilityBackendRegistry
    /// 就绪诊断文本：仅含 profile 名称与数据目录名。
    let readyMessage: String
}

/// 开发宿主组装入口：基目录由调用方注入，路径一律经开发命名空间派生。
enum DevHostBootstrap {
    /// 默认 profile slug（开发宿主固定标识）。
    static let defaultSlug = "dev"

    /// 以注入基目录与已校验 slug 组装开发宿主对象图。
    /// - Throws: PluginError—— slug 非法或基目录为空/相对路径。
    static func assemble(
        baseDirectory: URL,
        slug: DevelopmentProfileSlug
    ) throws -> DevHostAssembly {
        let profile = DevelopmentProfile(slug: slug)
        let dataDirectoryURL = try profile.dataDirectoryURL(baseDirectory: baseDirectory)
        let catalog = PluginCatalog()
        let backend = FilePluginManagementBackend(directory: dataDirectoryURL)
        let managementStore = PluginManagementStore(
            backend: backend,
            clock: SystemMonotonicOperationClock()
        )
        // 默认只用假系统能力面：空注册表即「未装配真实系统能力后端」，
        // 任何能力请求将由内核按未注册拒绝，绝不回退到真实系统能力。
        let capabilityRegistry = CapabilityBackendRegistry()
        let readyMessage = "MacToolDevHost ready"
            + " profile=\(slug.rawValue)"
            + " dataDirectoryName=\(profile.dataDirectoryName)"
            + " usesFakeSystemCapabilities=true"
        return DevHostAssembly(
            profile: profile,
            dataDirectoryURL: dataDirectoryURL,
            catalog: catalog,
            managementStore: managementStore,
            capabilityRegistry: capabilityRegistry,
            readyMessage: readyMessage
        )
    }

    /// 默认基目录：用户 Application Support 目录（路径本身不输出到
    /// 诊断；开发数据目录由此经命名空间派生，与生产目录分段隔离）。
    static func defaultBaseDirectory() throws -> URL {
        try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
    }
}

/// 开发宿主应用委托：启动时组装并输出就绪诊断，无业务窗口。
final class MacToolDevHostAppDelegate: NSObject, NSApplicationDelegate {
    private var assembly: DevHostAssembly?

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            let slug = try DevelopmentProfileSlug(DevHostBootstrap.defaultSlug)
            let assembled = try DevHostBootstrap.assemble(
                baseDirectory: DevHostBootstrap.defaultBaseDirectory(),
                slug: slug
            )
            assembly = assembled
            // 就绪诊断仅含 profile 名称与数据目录名，不含完整路径与凭据信息。
            print(assembled.readyMessage)
        } catch {
            // 失败诊断不回显路径或凭据类信息。
            print("MacToolDevHost bootstrap failed")
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        assembly = nil
    }
}

/// 应用入口（菜单栏形态，LSUIElement 见生成式 Info.plist）。
@main
enum MacToolDevHostMain {
    static func main() {
        let application = NSApplication.shared
        let delegate = MacToolDevHostAppDelegate()
        application.delegate = delegate
        application.run()
    }
}
