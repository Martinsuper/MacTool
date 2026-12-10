//
// PluginScope.swift
// MacTool 插件平台 · PluginSDK 模块 · Public
//
// 运行作用域（docs/plugin-sdk-protocol.md 第 4 节、
// docs/plugin-development.md 第 6 节）：
// - 所有任务与资源必须归属操作或插件作用域，禁止无归属任务与
//   遗失的后台任务；
// - track(token:)：登记运行令牌（监听、热键、窗口、租约等）；
// - spawn(operation:)：把后台工作纳入作用域跟踪；
// - close()：关闭作用域（幂等）；关闭后拒绝新增资源与任务，
//   兜底回收由宿主执行（关闭幂等是宿主状态机契约）。
//

import CoreTypes
import Foundation

/// 作用域跟踪令牌的类别：宿主按类别做统一回收与残留统计。
public enum ScopeTokenKind: String, CaseIterable, Sendable, Hashable, Codable {
    /// 受管监听（NativeLifecycleAccess.subscribe 签发）。
    case listener
    /// 动态热键。
    case hotkey
    /// 受管窗口/浮层。
    case window
    /// 数据租约。
    case lease
    /// 作用域内的后台任务。
    case task
}

/// 作用域跟踪令牌：类别 + 不透明标识。
public struct ScopeTrackedToken: Sendable, Hashable, CustomStringConvertible {
    /// 令牌类别。
    public let kind: ScopeTokenKind
    /// 不透明标识（非空可见 ASCII，最长 256 字节）。
    public let identifier: String

    /// 公开构造：标识非法抛 `PluginError`（kind: invalidState）。
    public init(kind: ScopeTokenKind, identifier: String) throws {
        self.kind = kind
        self.identifier = try SDKValueValidation.opaqueIdentifier(identifier)
    }

    /// 由生命周期令牌构造监听跟踪令牌。
    public init(listener token: LifecycleToken) throws {
        try self.init(kind: .listener, identifier: token.rawValue)
    }

    /// 由生命周期令牌构造热键跟踪令牌。
    public init(hotkey token: LifecycleToken) throws {
        try self.init(kind: .hotkey, identifier: token.rawValue)
    }

    /// 由租约构造资源租约跟踪令牌。
    public init(lease leaseID: LeaseID) throws {
        try self.init(kind: .lease, identifier: leaseID.rawValue)
    }

    public var description: String { "\(kind.rawValue)(\(identifier))" }
}

/// 插件运行作用域：令牌、任务与回收的统一入口。
/// 关闭后拒绝新增资源；宿主兜底回收并统计残留。
public protocol PluginScope: Sendable {
    /// 登记运行令牌；作用域已关闭时抛 `PluginError`
    /// （kind: invalidState）。
    func track(token: ScopeTrackedToken) async throws

    /// 把后台工作纳入作用域跟踪；作用域关闭时抛 `PluginError`。
    /// 工作必须可取消并尽快返回；禁止脱离作用域的任务。
    func spawn(operation: @Sendable () async throws -> Void) async throws

    /// 关闭作用域；幂等，重复调用无副作用。
    /// 关闭后 `track`/`spawn` 拒绝新增；已登记内容由宿主统一回收。
    func close() async
}
