//
// ProtocolMethod.swift
// MacTool 插件平台 · PluginSDK 模块 · Protocol
//
// 协议方法目录（docs/plugin-sdk-protocol.md 第 8 节）：
// - 枚举固化 1.0 协议全部 18 个方法/通知的机器可读名称；
// - direction 记录发起方向；task.progress 是唯一通知（无响应）；
// - category 区分控制消息与业务消息：控制消息容忍新增可选字段
//   （第 2.1、14 节兼容规则），业务消息拒绝 schema 不允许的字段。
//

/// 方法发起方向。
public enum ProtocolMethodDirection: Sendable, Hashable {
    /// 宿主发起（宿主 → 插件）。
    case hostToPlugin
    /// 插件发起（插件 → 宿主）。
    case pluginToHost
}

/// 消息类别：决定未知字段的兼容性行为。
public enum ProtocolMessageCategory: Sendable, Hashable {
    /// 控制消息：容忍未使用的新增可选字段。
    case control
    /// 业务消息：拒绝 schema 不允许的未知字段。
    case business
}

/// 1.0 协议方法目录：rawValue 即线上方法名。
public enum ProtocolMethod: String, CaseIterable, Sendable, Hashable {
    case pluginInitialize = "plugin.initialize"
    case pluginActivate = "plugin.activate"
    case pluginDeactivate = "plugin.deactivate"
    case pluginHealth = "plugin.health"
    case commandExecute = "command.execute"
    case serviceInvoke = "service.invoke"
    case capabilityRequest = "capability.request"
    case taskCancel = "task.cancel"
    case taskProgress = "task.progress"
    case streamAppend = "stream.append"
    case resourceCreate = "resource.create"
    case resourceRead = "resource.read"
    case resourceWrite = "resource.write"
    case resourceSeal = "resource.seal"
    case resourceRetain = "resource.retain"
    case resourceRelease = "resource.release"
    case settingsSnapshot = "settings.snapshot"
    case settingsUpdate = "settings.update"

    /// 发起方向（第 8 节方法目录）。
    public var direction: ProtocolMethodDirection {
        switch self {
        case .pluginInitialize, .pluginActivate, .pluginDeactivate, .pluginHealth,
            .commandExecute, .serviceInvoke, .taskCancel:
            return .hostToPlugin
        case .capabilityRequest, .taskProgress, .streamAppend, .resourceCreate,
            .resourceRead, .resourceWrite, .resourceSeal, .resourceRetain,
            .resourceRelease, .settingsSnapshot, .settingsUpdate:
            return .pluginToHost
        }
    }

    /// 是否为通知（无 id、无响应）。1.0 仅 task.progress。
    public var isNotification: Bool {
        self == .taskProgress
    }

    /// 控制消息与业务消息的划分：
    /// - 生命周期、健康、取消与进度为控制消息，容忍新增可选字段；
    /// - 命令、服务、能力、流式、资源与设置为业务消息，未知字段拒绝。
    public var category: ProtocolMessageCategory {
        switch self {
        case .pluginInitialize, .pluginActivate, .pluginDeactivate, .pluginHealth,
            .taskCancel, .taskProgress:
            return .control
        case .commandExecute, .serviceInvoke, .capabilityRequest, .streamAppend,
            .resourceCreate, .resourceRead, .resourceWrite, .resourceSeal,
            .resourceRetain, .resourceRelease, .settingsSnapshot, .settingsUpdate:
            return .business
        }
    }
}
