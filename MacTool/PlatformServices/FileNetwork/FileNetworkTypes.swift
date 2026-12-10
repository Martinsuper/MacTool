//
// FileNetworkTypes.swift
// MacTool 插件平台 · PlatformServices 模块 · FileNetwork
//
// T26 共享类型（docs/plugin-implementation-tasks.md T26；
// docs/plugin-sdk-protocol.md 第 4、11、12 节）：
// - 账户作用域：凭据库与文件根目录均按（插件, 账户）绑定，隔离取用；
// - 能力常量：file.read / file.write / network.egress；
// - 本地后端处理协议与上下文：形态对齐内核 CapabilityBackendHandler /
//   CapabilityBackendContext，但定义于本模块，PlatformServices 不导入
//   PluginKernel；由后续组装侧桥接到内核注册表。
//
// 模块边界：本目录只允许 import PluginSDK 与 Foundation。PluginSDK 已
// 传递导出 CoreTypes 与 ServiceContracts，故可直接引用 JSONValue 与
// 类型化 ID，不需要（也不允许）单独 import CoreTypes。
//
// swiftlint:disable force_try
// 理由：能力常量均为已核对命名空间 ID 字面量，运行期不解析外部输入。

import Foundation
import PluginSDK

// MARK: - 账户作用域

/// 账户标识：插件内由宿主/用户选择的账户引用，与插件 ID 共同构成
/// 凭据与文件根目录的作用域键。不透明、可比较、可发送；非法值一律拒绝。
public struct PluginAccountID: Sendable, Hashable, CustomStringConvertible {
    /// 账户标识最大字节数。
    public static let maximumBytes = 128

    /// 传输用原始字符串。
    public let rawValue: String

    /// 公开构造：非空、可见 ASCII、无路径分隔符与控制字符。
    public init(_ rawValue: String) throws {
        guard !rawValue.isEmpty else {
            throw PluginError.permissionDenied("账户标识不能为空")
        }
        guard rawValue.utf8.count <= Self.maximumBytes else {
            throw PluginError.permissionDenied("账户标识超过 \(Self.maximumBytes) 字节上限")
        }
        for scalar in rawValue.unicodeScalars {
            let value = scalar.value
            let visibleASCII = value >= 0x21 && value <= 0x7E
            let pathSeparator = value == 0x2F || value == 0x5C
            guard visibleASCII, !pathSeparator else {
                throw PluginError.permissionDenied("账户标识含非法字符")
            }
        }
        self.rawValue = rawValue
    }

    public var description: String { "PluginAccountID(\(rawValue))" }
}

// MARK: - 能力常量

/// T26 负责的受管能力 ID。字符串均为合法命名空间 ID，故在编译期常量处
/// 使用 `try!`（与诊断脱敏器中固定正则的构造方式一致）；运行期不解析插件输入。
public enum FileNetworkCapability {
    /// 受管文件读取。
    public static let fileRead = try! CapabilityID("file.read")
    /// 受管文件写入。
    public static let fileWrite = try! CapabilityID("file.write")
    /// 受管网络出口。
    public static let networkEgress = try! CapabilityID("network.egress")

    /// 本处理器支持的能力集合。
    public static let supported: [CapabilityID] = [fileRead, fileWrite, networkEgress]

    /// 是否属于本模块处理范围。
    public static func isSupported(_ capability: CapabilityID) -> Bool {
        supported.contains(capability)
    }
}

// MARK: - 本地后端上下文

/// 本地能力后端上下文：与内核 `CapabilityBackendContext` 同形，供组装侧
/// 桥接。身份由宿主注入，后端不得信任 input 中自报身份，也不得据此扩大
/// 授权；长循环与分块工作须主动调用 `checkCancellation()`。
public struct FileNetworkBackendContext: Sendable {
    /// 调用方插件（宿主权威身份）。
    public let callerPluginID: PluginID
    /// 调用方运行代次。
    public let generation: GenerationID
    /// 父操作标识（调用方业务操作）。
    public let parentOperationID: OperationID
    /// 本次代理子操作标识。
    public let childOperationID: OperationID
    /// 进入后端时的剩余预算毫秒（只读，不可延长）。
    public let remainingBudgetMs: Int64

    private let cancellationChecker: @Sendable () -> Bool

    /// 公开构造：取消检查闭包捕获子操作信号。
    public init(
        callerPluginID: PluginID,
        generation: GenerationID,
        parentOperationID: OperationID,
        childOperationID: OperationID,
        remainingBudgetMs: Int64,
        cancellationChecker: @Sendable @escaping () -> Bool
    ) {
        self.callerPluginID = callerPluginID
        self.generation = generation
        self.parentOperationID = parentOperationID
        self.childOperationID = childOperationID
        self.remainingBudgetMs = remainingBudgetMs
        self.cancellationChecker = cancellationChecker
    }

    /// 检查取消；已请求取消时抛 `PluginError`（kind: cancelled）。
    public func checkCancellation() throws {
        if cancellationChecker() {
            throw PluginError.cancelled(
                "文件网络能力后端执行已被取消",
                operationID: childOperationID
            )
        }
    }
}

// MARK: - 本地后端处理协议

/// 本地后端处理协议：与内核 `CapabilityBackendHandler` 同形，便于组装
/// 侧将本处理器桥接到内核后端注册表。实现只信任 context 中的宿主身份，
/// 输出不含秘密、根外路径与凭据原文。
public protocol FileNetworkBackendHandler: Sendable {
    /// 执行能力请求并返回能力输出（JSONValue）。
    func handle(
        capability: CapabilityID,
        input: JSONValue,
        context: FileNetworkBackendContext
    ) async throws -> JSONValue
}

// MARK: - 内部辅助

/// T26 统一错误与摘要构造：所有摘要经诊断脱敏器处理后再对外输出。
enum FileNetworkSupport {
    static func denied(_ message: String) -> PluginError {
        PluginError.permissionDenied(message)
    }

    static func quota(_ message: String) -> PluginError {
        PluginError.quotaExceeded(message)
    }

    static func summary(_ text: String) -> String {
        DiagnosticsRedactor.redactSummary(text)
    }

    /// 作用域键：使用 ID 中禁止出现的分隔符，避免组合歧义。
    static func scopeKey(plugin: PluginID, account: PluginAccountID) -> String {
        "\(plugin.rawValue)\u{1F}\(account.rawValue)"
    }
}

// swiftlint:enable force_try
