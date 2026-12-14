//
// SystemCapabilityHandler.swift
// MacTool 插件平台 · PlatformServices 模块 · Capabilities
//
// system.open / system.frontmost-app / system.selected-text 标准能力后端
// （design 第 4 节）：
// - system.open 只放行 http / https / file 三类 scheme（其余一律
//   permissionDenied，且绝不触达系统打开服务），http/https 还须有主机、
//   file 须为文件 URL；
// - 前台应用与选中文本经可注入 SystemCapabilityService 缝隙：生产为
//   AppKit 实现（NSWorkspace + Accessibility 聚焦元素），测试使用内存
//   替身返回固定事实，零真实窗口操作。
//

import AppKit
import Foundation
import PluginSDK

// MARK: - 前台应用快照与服务缝隙

/// 前台应用快照：仅可安全输出的事实字段。
public struct FrontmostAppSnapshot: Sendable, Hashable {
    /// 应用 bundle 标识（未知时为 nil）。
    public let bundleID: String?
    /// 应用显示名（未知时为 nil）。
    public let name: String?
    /// 应用进程标识（未知时为 nil）。
    public let pid: Int32?

    /// 公开构造。
    public init(bundleID: String? = nil, name: String? = nil, pid: Int32? = nil) {
        self.bundleID = bundleID
        self.name = name
        self.pid = pid
    }
}

/// 系统能力服务缝隙：真实打开 URL、查询前台应用与选中文本。
public protocol SystemCapabilityService: Sendable {
    /// 使用系统默认方式打开已通过 scheme 校验的 URL；返回是否成功受理。
    func openURL(_ url: URL) async throws -> Bool

    /// 当前前台应用快照；无前台应用时返回 nil。
    func frontmostApp() async throws -> FrontmostAppSnapshot?

    /// 当前焦点元素选中文本；无选中或无辅助功能权限时返回 nil（不抛错）。
    func selectedText() async throws -> String?
}

/// AppKit 生产实现：NSWorkspace 打开/前台应用 + Accessibility 选中文本。
public final class AppKitSystemCapabilityService: SystemCapabilityService, @unchecked Sendable {
    /// 公开构造（无状态）。
    public init() {}

    public func openURL(_ url: URL) async throws -> Bool {
        // NSWorkspace.open 为同步受理调用；scheme 白名单已由处理器前置校验。
        NSWorkspace.shared.open(url)
    }

    public func frontmostApp() async throws -> FrontmostAppSnapshot? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        return FrontmostAppSnapshot(
            bundleID: app.bundleIdentifier,
            name: app.localizedName,
            pid: app.processIdentifier
        )
    }

    public func selectedText() async throws -> String? {
        // 系统级聚焦元素 → kAXSelectedText；任一步失败/无权限均返回 nil。
        let systemWide = AXUIElementCreateSystemWide()
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            systemWide, kAXFocusedUIElementAttribute as CFString, &focusedRef
        ) == .success, let focusedRef,
            CFGetTypeID(focusedRef) == AXUIElementGetTypeID() else {
            return nil
        }
        // 类型标识已核对为 AXUIElement 后做位级转换（条件向下转型恒成功不可用）。
        let focused = unsafeDowncast(focusedRef, to: AXUIElement.self)
        var valueRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            focused, kAXSelectedTextAttribute as CFString, &valueRef
        ) == .success, let valueRef, let text = valueRef as? String else {
            return nil
        }
        return text
    }
}

// MARK: - 能力处理器

/// system.* 后端。
public final class SystemCapabilityHandler: PlatformCapabilityHandling, @unchecked Sendable {
    /// system.open 允许的 scheme 白名单（design 第 4 节约束）。
    public static let allowedOpenSchemes: Set<String> = ["http", "https", "file"]

    private let service: any SystemCapabilityService

    /// 公开构造：注入系统能力服务（缺省 AppKit 生产实现）。
    public init(service: any SystemCapabilityService = AppKitSystemCapabilityService()) {
        self.service = service
    }

    public func handle(
        capability: CapabilityID,
        input: JSONValue,
        context: PlatformCapabilityContext
    ) async throws -> JSONValue {
        try context.checkCancellation()
        let object = try CapabilityJSONSupport.object(input, capability: capability)
        switch capability {
        case StandardCapabilityID.systemOpen:
            let target = try CapabilityJSONSupport.requiredString(
                "target", in: object, capability: capability
            )
            let url = try Self.validatedOpenURL(target)
            let opened = try await service.openURL(url)
            try context.checkCancellation()
            return .object(["opened": .bool(opened)])
        case StandardCapabilityID.systemFrontmostApp:
            let snapshot = try await service.frontmostApp()
            try context.checkCancellation()
            guard let snapshot else { return .object([:]) }
            var result: [String: JSONValue] = [:]
            if let bundleID = snapshot.bundleID { result["bundleID"] = .string(bundleID) }
            if let name = snapshot.name { result["name"] = .string(name) }
            if let pid = snapshot.pid { result["pid"] = .number(.int(Int64(pid))) }
            return .object(result)
        case StandardCapabilityID.systemSelectedText:
            let text = try await service.selectedText()
            try context.checkCancellation()
            guard let text else { return .object([:]) }
            return .object(["text": .string(text)])
        default:
            throw PluginError.permissionDenied(
                "能力 \(capability.rawValue) 不属于系统处理范围",
                operationID: context.childOperationID
            )
        }
    }

    /// system.open 目标校验：scheme 白名单 + 主机/文件形态校验。
    /// 校验不通过一律 permissionDenied（危险 scheme 不进入打开服务）。
    static func validatedOpenURL(_ target: String) throws -> URL {
        let containsWhitespaceOrControl = target.unicodeScalars.contains {
            CharacterSet.whitespacesAndNewlines.contains($0)
                || CharacterSet.controlCharacters.contains($0)
        }
        guard !containsWhitespaceOrControl, let url = URL(string: target),
            let scheme = url.scheme?.lowercased(),
            allowedOpenSchemes.contains(scheme) else {
            throw PluginError.permissionDenied(
                "system.open 只允许 http、https、file 三类 scheme"
            )
        }
        switch scheme {
        case "http", "https":
            guard let host = url.host, !host.isEmpty else {
                throw PluginError.permissionDenied("system.open 的 \(scheme) 目标缺少主机")
            }
        case "file":
            guard url.isFileURL else {
                throw PluginError.permissionDenied("system.open 的 file 目标必须是文件路径")
            }
        default:
            throw PluginError.permissionDenied(
                "system.open 只允许 http、https、file 三类 scheme"
            )
        }
        return url
    }
}
