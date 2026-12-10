//
// DeclarativeUISaver.swift
// MacTool App · PluginPlatform（应用组装面，不引用任何业务 Controller）
//
// 声明式设置保存缝隙生产实现（T41）：以真实 PluginSettingsStore
// 装配，snapshot/update 的 revision 语义原样透传，不另造平行存储。
// 工厂入口为 ProductionPluginPlatform.makeDeclarativeSettingsSaver
// （增量方法，既有对象图不变；每次调用新建存储实例并按贡献路由
// 注册，与生产激活器同 settings 目录口径一致）。
//
// 本文件导入平台模块（PluginKernel / PluginSDK / PluginUI），
// 属 App 接线层允许范围；不导入 SwiftUI/AppKit。
//

import Foundation
import PluginKernel
import PluginSDK
import PluginUI

/// 声明式设置保存缝隙生产实现：转发真实设置存储的快照与
/// 条件写入，revision 校验与冲突错误由存储原样产生。
struct ProductionDeclarativeSettingsSaver: DeclarativeSettingsSaving, Sendable {
    /// 真实设置存储（与生产激活器同存储目录口径）。
    let store: PluginSettingsStore
    /// 贡献路由。
    let route: SettingsRoute

    /// 读取当前快照（值 + revision）。
    func loadSnapshot() async throws -> SettingsSnapshot {
        try await store.snapshot(as: route)
    }

    /// 按期望 revision 整份写入；成功返回新 revision，
    /// 冲突时由存储抛 revisionConflict（不静默覆盖）。
    func save(expectedRevision: Int64, values: JSONValue) async throws -> Int64 {
        try await store.update(
            expectedRevision: expectedRevision, values: values, for: route
        )
    }
}
