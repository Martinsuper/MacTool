//
// ResourceObjectError.swift
// MacTool 插件平台 · PluginKernel 模块 · Resources/Core
//
// 资源对象与租约的诊断快照、生命周期观察者与统一错误构造
// （docs/plugin-implementation-tasks.md T23；
// docs/plugin-sdk-protocol.md 第 11、12 节）：
// - ResourceLeaseSnapshot / ResourceObjectSnapshot：租约与资源对象的
//   不可变诊断快照，供记账、泄漏断言与 T24 交接诊断使用；
// - ResourceLeaseLifecycleObserver：租约签发/释放生命周期钩子，测试
//   与宿主可映射到 T07 TestKit 的 `ResourceCounter` 或其他记账设施；
// - ResourceObjectError：T23 全部失败统一以 `PluginError` 表达
//   （permissionDenied / resourceExpired / quotaExceeded / invalidState），
//   不引入独立 Error 类型，确保与协议第 12 节错误模型一致；
//   诊断消息不携带原始堆栈、文件私有路径、正文或密钥。
//

import Foundation
import PluginSDK

// MARK: - 租约快照

/// 资源租约的不可变诊断快照：归属（插件 / 操作）、访问模式与绝对
/// 过期时间（毫秒，注入时钟帧内；nil 表示未设期限）。
/// `access` 可由内核在资源密封后整体翻转为 readOnly。
public struct ResourceLeaseSnapshot: Sendable, Hashable, CustomStringConvertible {
    /// 租约标识。
    public let leaseID: LeaseID
    /// 数据对象标识。
    public let resourceID: ResourceID
    /// 持有者插件命名空间 ID。
    public let ownerPluginID: PluginID
    /// 签发时的操作标识（跨操作访问必须先 retain/handoff 移交）。
    public let operationID: OperationID
    /// 访问模式：writable（创建中）或 readOnly（已密封/只读输入）。
    public var access: ResourceAccessMode
    /// 绝对过期毫秒（注入时钟读数；nil 表示未设期限）。
    public let expiresAtMilliseconds: Int64?

    /// 仅供内核内部构造。
    init(
        leaseID: LeaseID,
        resourceID: ResourceID,
        ownerPluginID: PluginID,
        operationID: OperationID,
        access: ResourceAccessMode,
        expiresAtMilliseconds: Int64?
    ) {
        self.leaseID = leaseID
        self.resourceID = resourceID
        self.ownerPluginID = ownerPluginID
        self.operationID = operationID
        self.access = access
        self.expiresAtMilliseconds = expiresAtMilliseconds
    }

    public var description: String {
        "ResourceLease(\(leaseID.rawValue) → \(resourceID.rawValue), "
            + "\(ownerPluginID.rawValue)/\(operationID.rawValue), \(access.rawValue))"
    }
}

// MARK: - 资源对象快照

/// 资源对象的不可变诊断快照：归属、密封状态、长度、配额预留与
/// 溢出落盘信息。
public struct ResourceObjectSnapshot: Sendable, Equatable, CustomStringConvertible {
    /// 数据对象标识。
    public let resourceID: ResourceID
    /// 创建者插件命名空间 ID（配额记账归属）。
    public let ownerPluginID: PluginID
    /// 创建用途（已通过 SDK 校验的非空文本）。
    public let purpose: String
    /// 是否已密封为不可变只读数据。
    public let isSealed: Bool
    /// 已提交字节数。
    public let byteLength: Int64
    /// 当前配额预留字节数（密封后收敛为实际长度）。
    public let reservedBytes: Int64
    /// 是否已溢出落盘（不再占用内存工作集）。
    public let isSpilled: Bool
    /// 溢出文件 URL（未落盘为 nil）。
    public let spillFileURL: URL?

    /// 仅供内核内部构造。
    init(
        resourceID: ResourceID,
        ownerPluginID: PluginID,
        purpose: String,
        isSealed: Bool,
        byteLength: Int64,
        reservedBytes: Int64,
        isSpilled: Bool,
        spillFileURL: URL?
    ) {
        self.resourceID = resourceID
        self.ownerPluginID = ownerPluginID
        self.purpose = purpose
        self.isSealed = isSealed
        self.byteLength = byteLength
        self.reservedBytes = reservedBytes
        self.isSpilled = isSpilled
        self.spillFileURL = spillFileURL
    }

    public var description: String {
        "ResourceObject(\(resourceID.rawValue), \(ownerPluginID.rawValue), "
            + "\(byteLength)/\(reservedBytes)B, "
            + "\(isSealed ? "sealed" : "writable"), spilled: \(isSpilled))"
    }
}

// MARK: - 租约生命周期观察者

/// 租约生命周期观察者：签发与释放（含过期惰性回收与作用域关闭
/// 触发的释放）时通知记账/诊断钩子；实现不得重入内核资源访问
/// 入口，只做自身状态记账。
public protocol ResourceLeaseLifecycleObserver: AnyObject, Sendable {
    /// 租约签发成功。
    func leaseDidIssue(_ snapshot: ResourceLeaseSnapshot) async
    /// 租约释放（引用计数尚未归零时同样通知；数据销毁与否由内核裁决）。
    func leaseDidRelease(_ snapshot: ResourceLeaseSnapshot) async
}

extension ResourceLeaseLifecycleObserver {
    public func leaseDidIssue(_ snapshot: ResourceLeaseSnapshot) async {}
    public func leaseDidRelease(_ snapshot: ResourceLeaseSnapshot) async {}
}

// MARK: - 统一错误构造

/// 资源对象与租约的统一错误构造：全部失败以 `PluginError` 的平台
/// 保留类别表达（第 12 节），不引入独立 Error 类型。
public enum ResourceObjectError {
    /// permissionDenied（1002）：归属越权（跨插件未授权 / 跨操作未
    /// retain 移交），调用方需先完成交接或申请新租约。
    public static func permissionDenied(
        _ message: String, operationID: OperationID? = nil
    ) -> PluginError {
        PluginError.permissionDenied(message, operationID: operationID)
    }

    /// resourceExpired（1006）：已释放、已销毁或已过期的资源对象 /
    /// 租约 / 句柄。
    public static func resourceExpired(
        _ message: String, operationID: OperationID? = nil
    ) -> PluginError {
        PluginError.resourceExpired(message, operationID: operationID)
    }

    /// quotaExceeded（1007）：单对象 / 每插件 / 全局字节配额或内存
    /// 工作集超限；失败路径绝不泄露占位（预留先回滚再抛出）。
    public static func quotaExceeded(
        _ message: String, operationID: OperationID? = nil
    ) -> PluginError {
        PluginError.quotaExceeded(message, operationID: operationID)
    }

    /// invalidState（1001）：状态机或调用形态非法（密封后写入、
    /// 摘要不匹配、偏移不连续、同偏移异内容重写等）。
    public static func invalidState(
        _ message: String, operationID: OperationID? = nil
    ) -> PluginError {
        PluginError.invalidState(message, operationID: operationID)
    }
}
