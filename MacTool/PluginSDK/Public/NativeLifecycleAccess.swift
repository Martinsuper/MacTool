//
// NativeLifecycleAccess.swift
// MacTool 插件平台 · PluginSDK 模块 · Public
//
// 原生监听与动态热键接口（docs/plugin-sdk-protocol.md 第 4 节）：
// - 仅注入原生插件；外部插件不获得原生实时监听接口；
// - 该接口不弹授权、不执行上传或任意命令；只申请已声明且已获批的
//   长期监听令牌，全部绑定 PluginScope；
// - 事件触发的业务工作由内核创建新操作，长期监听属于插件生命周期，
//   不用无限期业务操作表示；
// - 描述符与令牌全部为强类型值：公开初始化，不引入 AppKit/SwiftUI。
//

import CoreTypes
import Foundation

// MARK: - 权限状态

/// 原生权限状态（不弹授权；既有权限和撤回状态可观测）。
public enum LifecyclePermissionStatus: String, CaseIterable, Sendable, Hashable, Codable {
    /// 已授权。
    case granted
    /// 已拒绝（含撤回）。
    case denied
    /// 尚未决定（宿主不会代为弹窗；业务按降级路径处理）。
    case notDetermined
    /// 被系统或策略限制。
    case restricted
}

/// 权限状态快照：能力 ID 与当前状态。
public struct PermissionStatusSnapshot: Sendable, Hashable {
    /// 对应的系统能力 ID。
    public let capabilityID: CapabilityID
    /// 当前权限状态。
    public let status: LifecyclePermissionStatus

    /// 公开构造。
    public init(capabilityID: CapabilityID, status: LifecyclePermissionStatus) {
        self.capabilityID = capabilityID
        self.status = status
    }
}

// MARK: - 监听订阅

/// 长期监听种类：全部属于插件生命周期，不由业务操作承载。
public enum LifecycleSubscriptionKind: String, CaseIterable, Sendable, Hashable, Codable {
    /// 系统剪贴板变化。
    case clipboardChange
    /// 输入事件 Tap（受管监听）。
    case inputTap
    /// 屏幕采集可用性。
    case screenCapture
    /// 前台窗口/应用变化。
    case windowActivity
    /// 目标应用激活状态。
    case applicationActivity
}

/// 监听订阅描述符：种类、对应能力与用途说明。
/// 宿主校验能力已声明且已获批后才签发令牌。
public struct LifecycleSubscriptionDescriptor: Sendable, Hashable {
    /// 监听种类。
    public let kind: LifecycleSubscriptionKind
    /// 对应的系统能力 ID。
    public let capabilityID: CapabilityID
    /// 用途说明（非空，≤ 128 码点）。
    public let purpose: String
    /// 种类相关的可选参数（由宿主按能力 schema 校验）。
    public let options: JSONValue?

    /// 公开构造：purpose 非空且 ≤ 128 码点，否则抛 `PluginError`。
    public init(
        kind: LifecycleSubscriptionKind,
        capabilityID: CapabilityID,
        purpose: String,
        options: JSONValue? = nil
    ) throws {
        self.kind = kind
        self.capabilityID = capabilityID
        self.purpose = try SDKValueValidation.purpose(purpose)
        self.options = options
    }
}

// MARK: - 动态热键

/// 动态热键修饰键集合（虚拟键码与修饰语义由宿主托管）。
public struct HotkeyModifiers: OptionSet, Sendable, Hashable, Codable {
    public let rawValue: UInt

    public init(rawValue: UInt) {
        self.rawValue = rawValue
    }

    /// ⌘ Command。
    public static let command = HotkeyModifiers(rawValue: 1 << 0)
    /// ⌥ Option。
    public static let option = HotkeyModifiers(rawValue: 1 << 1)
    /// ⌃ Control。
    public static let control = HotkeyModifiers(rawValue: 1 << 2)
    /// ⇧ Shift。
    public static let shift = HotkeyModifiers(rawValue: 1 << 3)
    /// 🌐 Function（地球键）。
    public static let function = HotkeyModifiers(rawValue: 1 << 4)
}

/// 动态热键绑定：插件运行期创建、随运行作用域回收的快捷键。
/// 静态快捷键绑定由宿主托管（休眠插件可被静态热键激活）；
/// 动态热键冲突与占用由宿主裁决。
public struct DynamicHotkeyBinding: Sendable, Hashable {
    /// 虚拟键码（≥ 0；平台键值映射由宿主解释）。
    public let keyCode: Int64
    /// 修饰键集合。
    public let modifiers: HotkeyModifiers
    /// 用途说明（非空，≤ 128 码点）。
    public let purpose: String

    /// 公开构造：keyCode 非负、purpose 非空且 ≤ 128 码点，
    /// 否则抛 `PluginError`（kind: invalidState）。
    public init(
        keyCode: Int64, modifiers: HotkeyModifiers, purpose: String
    ) throws {
        guard keyCode >= 0 else {
            throw PluginError.invalidState("热键虚拟键码不能为负数")
        }
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.purpose = try SDKValueValidation.purpose(purpose)
    }
}

// MARK: - 令牌与接口

/// 生命周期令牌：宿主为监听/热键签发的回收凭证；令牌随运行作用域
/// 回收，再激活必须重新申请，不能复用已失效句柄。
public enum LifecycleTokenRole: IdentifierRole {
    public static let roleDisplayName = "lifecycleToken"
    public static let format: IdentifierFormat = .opaque
}

/// 生命周期令牌类型（不透明 ID；校验复用 CoreTypes 规则）。
public typealias LifecycleToken = TypedID<LifecycleTokenRole>

/// 原生监听与动态热键的受管入口：仅注入原生插件。
/// 全部令牌绑定 PluginScope；停用时随作用域统一回收。
public protocol NativeLifecycleAccess: Sendable {
    /// 查询既有权限状态；不弹授权（T27-01 契约）。
    func permissionStatus() async -> PermissionStatusSnapshot

    /// 创建受管监听；返回绑定当前运行作用域的令牌。
    /// 未声明或未获批的能力抛 `PluginError`（kind: permissionDenied）。
    func subscribe(descriptor: LifecycleSubscriptionDescriptor) async throws -> LifecycleToken

    /// 注册动态热键；返回绑定当前运行作用域的令牌。
    /// 冲突或超限抛 `PluginError`。
    func registerHotkey(binding: DynamicHotkeyBinding) async throws -> LifecycleToken
}
