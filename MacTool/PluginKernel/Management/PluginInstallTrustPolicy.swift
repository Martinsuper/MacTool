//
// PluginInstallTrustPolicy.swift
// MacTool 插件平台 · PluginKernel 模块 · Management
//
// 安装信任裁决（T32，docs/plugin-implementation-tasks.md T32；
// docs/plugin-architecture.md 第 10 节「确认信任与能力授权」）：
// - PackageTrustVerdict：可信 / 需确认 / 拒绝三态裁决，由注入的
//   PackageTrustPolicy 给出；策略只读身份与 T30 验证报告，不读包正文；
// - PackageTrustConfirmation：宿主确认值，必须与（插件 ID, 版本）精确
//   匹配才可放行「需确认」裁决；不匹配以结构化拒绝结束事务；
// - 策略「拒绝」为终局裁决：宿主确认值不能覆盖显式拒绝。
//

import Foundation
import PluginSDK

/// 包信任裁决：完整性验证通过后的独立信任关口结论。
public enum PackageTrustVerdict: Sendable, Hashable, Equatable, CaseIterable {
    /// 可信：直接继续安装事务。
    case trusted
    /// 需确认：须传入与（插件 ID, 版本）精确匹配的宿主确认值才可继续。
    case confirmationRequired
    /// 拒绝：结构化拒绝，事务终止且不触达暂存登记。
    case rejected
}

/// 宿主信任确认值：与候选插件身份精确绑定（插件 ID + 版本缺一不可）。
public struct PackageTrustConfirmation: Sendable, Hashable, Equatable {
    /// 确认的插件稳定命名空间 ID。
    public let pluginID: PluginID
    /// 确认的插件版本。
    public let pluginVersion: SemanticVersion

    /// 公开构造。
    public init(pluginID: PluginID, pluginVersion: SemanticVersion) {
        self.pluginID = pluginID
        self.pluginVersion = pluginVersion
    }

    /// 与给定插件身份是否精确匹配（两分量同时相等）。
    public func matches(pluginID: PluginID, version: SemanticVersion) -> Bool {
        self.pluginID == pluginID && pluginVersion == version
    }

    /// 与给定 `PluginIdentity` 是否精确匹配。
    public func matches(_ identity: PluginIdentity) -> Bool {
        matches(pluginID: identity.pluginID, version: identity.pluginVersion)
    }
}

/// 包信任策略（可注入缝隙）：基于候选身份与 T30 完整性验证报告给出
/// 信任裁决。真实策略（发布者信誉、签名状态、开发模式等门槛）由宿主
/// 装配注入；内核只定义裁决口径与确认匹配语义。
public protocol PackageTrustPolicy: Sendable {
    /// 评估候选包信任：返回可信 / 需确认 / 拒绝。
    /// - Parameters:
    ///   - identity: 候选插件身份（插件 ID + 版本，来自候选清单）；
    ///   - verificationReport: T30 完整性验证通过报告（模式与签名状态
    ///     已在其中明确区分，策略可据此分流）。
    func evaluateTrust(
        for identity: PluginIdentity,
        verificationReport: PackageVerificationReport
    ) async -> PackageTrustVerdict
}
