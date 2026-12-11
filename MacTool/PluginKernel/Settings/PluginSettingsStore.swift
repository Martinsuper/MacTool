//
// PluginSettingsStore.swift
// MacTool 插件平台 · PluginKernel 模块 · Settings
//
// 插件设置存储（docs/plugin-implementation-tasks.md T13、
// docs/plugin-development.md 第 5.1/5.2 节、docs/plugin-sdk-protocol.md
// 第 4、8.1 节）：
// - 按插件 PluginID 隔离命名空间：每条路由登记归属插件与配置 schema，
//   路由全局唯一，重复注册视为冲突拒绝；
// - 读取为一次操作快照：存储缺失字段从 schema 的 properties.defaultValue
//   显式填入快照，但默认值绝不回写持久化原始存储（default 不视作
//   自动写入）；显式参数经 effectiveValues 合成时优先于快照值；
// - 写入为整份替换 + expectedRevision 条件比较：schema 校验失败拒绝，
//   版本不一致抛 revisionConflict 且绝不静默覆盖；成功单调递增 revision；
// - 持久化（可选目录，StrictJSON 编码）：重新初始化指向同一目录可完整
//   恢复已保存配置与 revision；存储无生命周期门控，插件停用/休眠期间
//   其配置仍可读写。路由注册为运行时状态，宿主重开存储后需重新注册
//   （与 schema 元数据由清单重新绑定的流程一致）。
//

import Foundation
import PluginSDK

/// 插件设置存储：公开 actor，实现 `SettingsAccess`。
public actor PluginSettingsStore: SettingsAccess {
    /// 持久化目录；nil 表示纯内存模式（不落盘）。
    public let storageDirectory: URL?

    /// 单条路由的登记与状态。
    private struct Entry {
        /// 归属插件（命名空间隔离）。
        var pluginID: PluginID
        /// 该路由的配置 schema。
        var schema: JSONSchema
        /// 当前配置版本（非负，单调递增）。
        var revision: Int64
        /// 已显式写入的原始存储值（不含 schema 默认值）。
        var storedValues: [String: JSONValue]
        /// 是否已从持久化目录加载。
        var isLoaded: Bool
    }

    private var entries: [SettingsRoute: Entry] = [:]

    /// 以可选持久化目录构造；目录不存在时在首次写入时创建。
    public init(storageDirectory: URL? = nil) {
        self.storageDirectory = storageDirectory
    }

    // MARK: - 注册与归属查询

    /// 注册清单声明的设置贡献（路由 + schema 及其归属插件）。
    /// 路由已注册（任何插件）即冲突，抛 `invalidState`。
    public func register(pluginID: PluginID, contribution: SettingsContribution) throws {
        let route = try SettingsRoute(contribution.route)
        try register(pluginID: pluginID, route: route, schema: contribution.schema)
    }

    /// 注册设置路由与其 schema 及归属插件；重复路由抛 `invalidState`。
    public func register(pluginID: PluginID, route: SettingsRoute, schema: JSONSchema) throws {
        guard entries[route] == nil else {
            throw PluginError.invalidState("设置路由已注册（冲突）：\(route.rawValue)")
        }
        entries[route] = Entry(
            pluginID: pluginID,
            schema: schema,
            revision: 0,
            storedValues: [:],
            isLoaded: false
        )
    }

    /// 查询路由归属插件；未注册返回 nil。
    public func pluginID(for route: SettingsRoute) -> PluginID? {
        entries[route]?.pluginID
    }

    /// 是否已注册该路由。
    public func isRegistered(route: SettingsRoute) -> Bool {
        entries[route] != nil
    }

    /// 已注册路由（按 route 字符串排序）。
    public func registeredRoutes() -> [SettingsRoute] {
        entries.keys.sorted { $0.rawValue < $1.rawValue }
    }

    /// Delete persistent values and invalidate cached routes for this plugin only.
    public func purge(pluginID: PluginID) throws {
        if let storageDirectory {
            let directory = storageDirectory.appendingPathComponent(pluginID.rawValue, isDirectory: true)
            if FileManager.default.fileExists(atPath: directory.path) {
                try FileManager.default.removeItem(at: directory)
            }
        }
        entries = entries.filter { $0.value.pluginID != pluginID }
    }

    // MARK: - SettingsAccess

    /// 读取一次操作快照：返还不可变快照（route、revision、values）。
    /// 存储中缺失的字段按对应路由 `JSONSchema.properties` 的
    /// `defaultValue` 显式填入返回快照；默认值不回写原始存储，
    /// revision 也不因读取而变化。
    public func snapshot(as route: SettingsRoute) async throws -> SettingsSnapshot {
        let entry = try loadedEntry(for: route)
        var effectiveValues = entry.storedValues
        if let properties = entry.schema.properties {
            for (key, subSchema) in properties where effectiveValues[key] == nil {
                if let defaultValue = subSchema.defaultValue {
                    effectiveValues[key] = defaultValue
                }
            }
        }
        return try SettingsSnapshot(
            route: route,
            revision: entry.revision,
            values: .object(effectiveValues)
        )
    }

    /// 整份替换条件写入：`values` 必须为对象并通过该路由的 schema，
    /// 且 `expectedRevision` 必须等于当前 revision，否则抛
    /// `revisionConflict` 且不改动原数据。成功后整份替换已显式写入值
    /// （不自动补入缺省字段）、单调递增 revision 并返回新版本号。
    public func update(
        expectedRevision: Int64, values: JSONValue, for route: SettingsRoute
    ) async throws -> Int64 {
        var entry = try loadedEntry(for: route)
        guard case .object(let object) = values else {
            throw PluginError.invalidState(
                "设置写入 values 必须为 JSON 对象（路由 \(route.rawValue)）"
            )
        }
        let failures = entry.schema.validate(values)
        guard failures.isEmpty else {
            let details: JSONValue = .object([
                "failures": .array(failures.map { .string("\($0)") })
            ])
            throw PluginError.businessFailure(
                "设置值未通过 schema 校验（路由 \(route.rawValue)）："
                    + "\(failures.first.map { "\($0)" } ?? "")",
                details: details
            )
        }
        guard expectedRevision == entry.revision else {
            let details: JSONValue = .object([
                "expectedRevision": .number(.int(expectedRevision)),
                "currentRevision": .number(.int(entry.revision))
            ])
            throw PluginError.revisionConflict(
                "配置版本冲突（路由 \(route.rawValue)）："
                    + "预期 \(expectedRevision)，实际 \(entry.revision)",
                details: details
            )
        }
        guard entry.revision < Int64.max else {
            throw PluginError.invalidState("配置版本已达上限（路由 \(route.rawValue)）")
        }
        let newRevision = entry.revision + 1
        // 先落盘、后提交内存状态：持久化失败时原配置与 revision 保持不变。
        try persist(
            pluginID: entry.pluginID,
            route: route,
            revision: newRevision,
            values: object
        )
        entry.revision = newRevision
        entry.storedValues = object
        entry.isLoaded = true
        entries[route] = entry
        return newRevision
    }

    // MARK: - 显式参数合成

    /// 合成生效配置：显式参数（对象）逐键优先于快照值（含 schema 默认值）。
    /// 显式参数不是对象时退回快照值本身。纯函数，不触碰存储。
    public static func effectiveValues(
        snapshot: SettingsSnapshot, explicitOverrides: JSONValue
    ) -> JSONValue {
        guard case .object(var merged) = snapshot.values else {
            return snapshot.values
        }
        if case .object(let overrides) = explicitOverrides {
            for (key, value) in overrides {
                merged[key] = value
            }
        }
        return .object(merged)
    }

    /// 实例入口，与静态合成逻辑一致（显式参数优先，否则快照值/默认值）。
    public func effectiveValues(
        snapshot: SettingsSnapshot, explicitOverrides: JSONValue
    ) -> JSONValue {
        Self.effectiveValues(snapshot: snapshot, explicitOverrides: explicitOverrides)
    }

    // MARK: - 持久化

    /// 取得路由条目并（在持久化模式下）懒加载已落盘的配置与 revision。
    /// 文件损坏抛 `invalidState` 且不覆盖原文件。
    private func loadedEntry(for route: SettingsRoute) throws -> Entry {
        guard var entry = entries[route] else {
            throw PluginError.invalidState("未注册的设置路由：\(route.rawValue)")
        }
        if entry.isLoaded {
            return entry
        }
        if let storageDirectory {
            let url = fileURL(pluginID: entry.pluginID, route: route, in: storageDirectory)
            if FileManager.default.fileExists(atPath: url.path) {
                entry = try decodePersisted(from: url, expected: entry, route: route)
            }
        }
        entry.isLoaded = true
        entries[route] = entry
        return entry
    }

    /// 解码单条路由的持久化文件并核对归属、路由、revision 与 values 形态。
    private func decodePersisted(
        from url: URL, expected: Entry, route: SettingsRoute
    ) throws -> Entry {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw PluginError.invalidState(
                "读取设置持久化失败（路由 \(route.rawValue)）"
            )
        }
        let json: JSONValue
        do {
            json = try StrictJSON.parse(data)
        } catch {
            throw PluginError.invalidState(
                "设置持久化已损坏（路由 \(route.rawValue)），拒绝覆盖"
            )
        }
        guard case .object(let object) = json,
            object["pluginID"] == .string(expected.pluginID.rawValue),
            object["route"] == .string(route.rawValue),
            case .number(let revisionNumber) = object["revision"],
            let revision = revisionNumber.intValue,
            revision >= 0,
            case .object(let values) = object["values"]
        else {
            throw PluginError.invalidState(
                "设置持久化结构不符（路由 \(route.rawValue)），拒绝覆盖"
            )
        }
        var decoded = expected
        decoded.revision = revision
        decoded.storedValues = values
        return decoded
    }

    /// 以 StrictJSON 原子落盘单条路由的原始存储值（不含默认值）。
    private func persist(
        pluginID: PluginID,
        route: SettingsRoute,
        revision: Int64,
        values: [String: JSONValue]
    ) throws {
        guard let storageDirectory else { return }
        let url = fileURL(pluginID: pluginID, route: route, in: storageDirectory)
        let fileJSON: JSONValue = .object([
            "pluginID": .string(pluginID.rawValue),
            "route": .string(route.rawValue),
            "revision": .number(.int(revision)),
            "values": .object(values)
        ])
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data(StrictJSON.encode(fileJSON)).write(to: url, options: [.atomic])
        } catch {
            throw PluginError.invalidState(
                "写入设置持久化失败（路由 \(route.rawValue)）"
            )
        }
    }

    /// 持久化路径：`<目录>/<PluginID>/<路由>.json`（两者均经命名空间校验，
    /// 不含路径分隔符）。按插件分目录实现命名空间隔离。
    private func fileURL(pluginID: PluginID, route: SettingsRoute, in directory: URL) -> URL {
        directory
            .appendingPathComponent(pluginID.rawValue, isDirectory: true)
            .appendingPathComponent(route.rawValue + ".json")
    }
}
