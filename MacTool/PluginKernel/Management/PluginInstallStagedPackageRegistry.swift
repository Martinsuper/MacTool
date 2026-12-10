//
// PluginInstallStagedPackageRegistry.swift
// MacTool 插件平台 · PluginKernel 模块 · Management
//
// 安装暂存登记（T32，docs/plugin-implementation-tasks.md T32；
// docs/plugin-architecture.md 第 8 节 staging/、第 10 节暂存步骤）：
// - 以可注入登记缝隙记录在途包（暂存标识、插件 ID、版本），供诊断与
//   测试观测在途状态，结束（成功/失败/回滚）时均无残留登记；
// - 登记不持有包字节与文件句柄，只登记身份事实；真实暂存目录的准备
//   与清理由宿主文件系统承担，本登记仅是事务内的可观测账本。
//

import Foundation
import PluginSDK

/// 在途暂存包登记：一次安装事务内的暂存身份事实。
public struct StagedPackageRecord: Sendable, Hashable, Equatable, CustomStringConvertible {
    /// 暂存标识（事务内唯一，由事务生成）。
    public let stagingID: String
    /// 插件稳定命名空间 ID。
    public let pluginID: PluginID
    /// 候选插件版本。
    public let pluginVersion: SemanticVersion

    /// 公开构造。
    public init(stagingID: String, pluginID: PluginID, pluginVersion: SemanticVersion) {
        self.stagingID = stagingID
        self.pluginID = pluginID
        self.pluginVersion = pluginVersion
    }

    public var description: String {
        "StagedPackage(\(stagingID), \(pluginID.rawValue)@\(pluginVersion.description))"
    }
}

/// 暂存登记缝隙（可注入）：登记在途包、按标识注销、快照查询。
/// 实现须线程安全；同标识重复登记视为编程错误由实现拒绝（抛错），
/// 注销不存在的标识为无操作（幂等清理）。
public protocol StagedPackageRegistry: Sendable {
    /// 登记一个在途暂存包。
    func registerStagedPackage(_ record: StagedPackageRecord) throws

    /// 按暂存标识注销（幂等：不存在时无操作）。
    func removeStagedPackage(stagingID: String)

    /// 当前全部在途登记（排序确定，供诊断与测试观测）。
    func stagedPackages() -> [StagedPackageRecord]
}

/// 内存暂存登记：进程内账本实现（无持久化意图，重启自然清空）。
public final class InMemoryStagedPackageRegistry: StagedPackageRegistry, @unchecked Sendable {
    private let lock = NSLock()
    private var recordsByID: [String: StagedPackageRecord] = [:]

    /// 公开构造。
    public init() {}

    public func registerStagedPackage(_ record: StagedPackageRecord) throws {
        lock.lock()
        defer { lock.unlock() }
        guard recordsByID[record.stagingID] == nil else {
            throw PluginError.invalidState(
                "暂存标识重复登记：\(record.stagingID)",
                details: .object([
                    "stagingID": .string(record.stagingID),
                    "pluginID": .string(record.pluginID.rawValue)
                ])
            )
        }
        recordsByID[record.stagingID] = record
    }

    public func removeStagedPackage(stagingID: String) {
        lock.lock()
        defer { lock.unlock() }
        recordsByID.removeValue(forKey: stagingID)
    }

    public func stagedPackages() -> [StagedPackageRecord] {
        lock.lock()
        defer { lock.unlock() }
        return recordsByID.values.sorted {
            if $0.pluginID.rawValue != $1.pluginID.rawValue {
                return $0.pluginID.rawValue < $1.pluginID.rawValue
            }
            if $0.pluginVersion != $1.pluginVersion {
                return $0.pluginVersion < $1.pluginVersion
            }
            return $0.stagingID < $1.stagingID
        }
    }
}
