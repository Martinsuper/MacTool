//
// HotkeyRegistryTypes.swift
// MacTool 插件平台 · PlatformServices 模块 · NativeLifecycle
//
// 全局热键注册表的公开记录类型（T27-02）：热键组合、动态登记记录、
// 休眠记录与不透明登记句柄。注册表本体见 HotkeyRegistry.swift。
//

import Foundation
import PluginSDK

/// 热键组合：虚拟键码 + 修饰键集合，是冲突裁决的最小单位。
/// 同一键码的不同修饰键组合互不冲突；修饰键书写顺序不影响相等性。
public struct HotkeyCombination: Hashable, Sendable {
    /// 虚拟键码（≥ 0）。
    public let keyCode: Int64
    /// 修饰键集合。
    public let modifiers: HotkeyModifiers

    /// 公开构造：键码负数抛 `PluginError`（kind: invalidState）。
    public init(keyCode: Int64, modifiers: HotkeyModifiers) throws {
        guard keyCode >= 0 else {
            throw PluginError.invalidState("热键虚拟键码不能为负数")
        }
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    /// 由动态热键绑定派生组合（绑定构造时已校验键码非负）。
    public init(binding: DynamicHotkeyBinding) {
        self.keyCode = binding.keyCode
        self.modifiers = binding.modifiers
    }
}

/// 不透明登记句柄：标识一次成功的动态登记；注销或批量释放后失效，
/// 已签发原始值永不复用，再激活必须重新登记取得新句柄。
public struct HotkeyRegistrationHandle: Hashable, Sendable, CustomStringConvertible {
    /// 句柄原始值（宿主生成，调用方按不透明值使用）。
    public let rawValue: String

    /// 公开构造：空值抛 `PluginError`（kind: invalidState）。
    public init(rawValue: String) throws {
        guard !rawValue.isEmpty else {
            throw PluginError.invalidState("热键登记句柄不能为空")
        }
        self.rawValue = rawValue
    }

    public var description: String { rawValue }
}

/// 一次动态登记的完整记录：句柄、所有者插件、绑定与后端登记句柄。
public struct HotkeyRegistration: Sendable, Hashable {
    /// 不透明登记句柄。
    public let handle: HotkeyRegistrationHandle
    /// 所有者插件 ID。
    public let owner: PluginID
    /// 已登记的动态热键绑定。
    public let binding: DynamicHotkeyBinding
    /// 系统后端返回的登记句柄（精确注销凭据）。
    public let backendHandle: String

    /// 公开构造。
    public init(
        handle: HotkeyRegistrationHandle,
        owner: PluginID,
        binding: DynamicHotkeyBinding,
        backendHandle: String
    ) {
        self.handle = handle
        self.owner = owner
        self.binding = binding
        self.backendHandle = backendHandle
    }

    /// 该登记占用的热键组合。
    public var combination: HotkeyCombination {
        HotkeyCombination(binding: binding)
    }
}

/// 休眠（静态）热键记录：所有者插件与绑定；登记期间不触达系统后端，
/// 仅供宿主在组合触发时解析休眠所有者并激活对应插件。
public struct DormantHotkeyRecord: Sendable, Hashable {
    /// 所有者插件 ID。
    public let owner: PluginID
    /// 休眠热键绑定；激活转登记时以原绑定触达后端。
    public let binding: DynamicHotkeyBinding

    /// 公开构造。
    public init(owner: PluginID, binding: DynamicHotkeyBinding) {
        self.owner = owner
        self.binding = binding
    }

    /// 该休眠项对应的热键组合。
    public var combination: HotkeyCombination {
        HotkeyCombination(binding: binding)
    }
}
