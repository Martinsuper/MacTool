//
// SettingsMirrorSync.swift
// MacTool 插件平台 · PluginSDK 模块 · Public
//
// 标量设置双向同步：宿主设置存储（声明式表单读写）↔ 插件本地存储
// （UserDefaults 键 / 配置 blob / 配置文件字段，由字段闭包注入读写）。
// - 宿主侧编辑经 revision 变化感知后镜像进本地存储，并回调 onApply
//   让插件做即时生效处理（刷新轮询间隔、重算保留策略等）；
// - 本地编辑经变更通知（UserDefaults）或轮询按差异合并回写存储；
// - 首次启动把本地已存在的显式值一次性迁入存储，此后存储为准、本地为镜像。
// 同步仅覆盖标量字段；操作型设置（导入导出、清空、绑定录制等）不走本层。
//

import Foundation

/// 设置镜像同步器（插件级实例，随激活创建、停用释放）。
@MainActor
public final class SettingsMirrorSync {
    /// 字段种类（与存储值形态对应）。
    public enum Kind {
        case bool, number, integer, string
    }

    /// 单个同步字段：短键（存储/表单）与本地读写闭包。
    public struct Field {
        public let shortKey: String
        public let kind: Kind
        /// 本地是否存在显式值（UserDefaults 字段查键在场；内存配置字段恒 true）。
        public let isPresent: () -> Bool
        /// 读本地当前值（缺失/不可读返回 nil）。
        public let read: () -> JSONValue?
        /// 写本地值（类型不符时忽略该次写入）。
        public let write: (JSONValue) -> Void

        public init(
            shortKey: String, kind: Kind,
            isPresent: @escaping () -> Bool,
            read: @escaping () -> JSONValue?,
            write: @escaping (JSONValue) -> Void
        ) {
            self.shortKey = shortKey
            self.kind = kind
            self.isPresent = isPresent
            self.read = read
            self.write = write
        }
    }

    /// UserDefaults 平铺字段工厂（插件进程标准域）。
    public static func defaultsField(
        shortKey: String, defaultsKey: String, kind: Kind, defaults: UserDefaults = .standard
    ) -> Field {
        Field(
            shortKey: shortKey, kind: kind,
            isPresent: { defaults.object(forKey: defaultsKey) != nil },
            read: { readDefaults(kind: kind, key: defaultsKey, defaults: defaults) },
            write: { writeDefaults(kind: kind, key: defaultsKey, value: $0, defaults: defaults) }
        )
    }

    private static func readDefaults(kind: Kind, key: String, defaults: UserDefaults) -> JSONValue? {
        switch kind {
        case .bool:
            return .bool(defaults.bool(forKey: key))
        case .number:
            return (try? JSONNumber(defaults.double(forKey: key))).map(JSONValue.number)
        case .integer:
            return .number(.int(Int64(defaults.integer(forKey: key))))
        case .string:
            guard let value = defaults.string(forKey: key) else { return nil }
            return .string(value)
        }
    }

    private static func writeDefaults(kind: Kind, key: String, value: JSONValue, defaults: UserDefaults) {
        switch kind {
        case .bool:
            if case .bool(let bool) = value { defaults.set(bool, forKey: key) }
        case .number:
            if case .number(let number) = value { defaults.set(number.doubleValue, forKey: key) }
        case .integer:
            if case .number(let number) = value, let intValue = number.intValue {
                defaults.set(Int(intValue), forKey: key)
            }
        case .string:
            if case .string(let string) = value { defaults.set(string, forKey: key) }
        }
    }

    private let access: any SettingsAccess
    private let route: SettingsRoute
    private let fields: [Field]
    private let pollInterval: TimeInterval?
    private let onApply: (@MainActor () -> Void)?
    private var lastSynced: [String: JSONValue] = [:]
    private var lastRevision: Int64 = -1
    private var lastPullAt = Date.distantPast
    private var applying = false
    private var pushTask: Task<Void, Never>?
    private var pollTask: Task<Void, Never>?
    private var observer: NSObjectProtocol?

    /// - Parameters:
    ///   - routeRaw: 设置路由（与清单 settings 贡献一致，命名空间格式）。
    ///   - pollInterval: 可选轮询周期（本地存储非 UserDefaults、或无轮询回路的插件用；
    ///     UserDefaults 型插件靠变更通知即可，传 nil 只启通知）。
    ///   - onApply: 存储值镜像进本地后回调（插件做即时生效处理）。
    public init(
        access: any SettingsAccess,
        routeRaw: String,
        fields: [Field],
        pollInterval: TimeInterval? = nil,
        onApply: (@MainActor () -> Void)? = nil
    ) throws {
        self.access = access
        self.route = try SettingsRoute(routeRaw)
        self.fields = fields
        self.pollInterval = pollInterval
        self.onApply = onApply
    }

    /// 启动同步：先迁入本地既有显式值，再拉取存储镜像，之后监听两侧变化。
    public func start() async {
        await push()
        await pullFromStore(force: true)
        observer = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in await self?.pushDebounced() }
        }
        if let pollInterval {
            pollTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: UInt64(pollInterval * 1_000_000_000))
                    guard !Task.isCancelled else { break }
                    await self?.syncCycleThrottled()
                }
            }
        }
    }

    public func stop() {
        if let observer {
            NotificationCenter.default.removeObserver(observer)
            self.observer = nil
        }
        pushTask?.cancel()
        pushTask = nil
        pollTask?.cancel()
        pollTask = nil
    }

    /// 节流拉取（控制器轮询回路调用，内部 2 秒节流）。
    public func syncFromStoreThrottled() async {
        guard Date().timeIntervalSince(lastPullAt) >= 2 else { return }
        await pullFromStore(force: false)
    }

    /// 轮询周期：先拉取镜像，再把本地差异合并回写（本地存储为文件/blob 时靠此感知）。
    private func syncCycleThrottled() async {
        guard Date().timeIntervalSince(lastPullAt) >= 2 else { return }
        await pullFromStore(force: false)
        await push()
    }

    private func pullFromStore(force: Bool) async {
        lastPullAt = Date()
        guard let snapshot = try? await access.snapshot(as: route) else { return }
        guard force || snapshot.revision != lastRevision else { return }
        guard case .object(let values) = snapshot.values else { return }
        applying = true
        for field in fields {
            if let value = values[field.shortKey] {
                field.write(value)
            }
        }
        applying = false
        lastSynced = values
        lastRevision = snapshot.revision
        onApply?()
    }

    private func pushDebounced() async {
        guard !applying else { return }
        pushTask?.cancel()
        pushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            await self?.push()
        }
    }

    /// 把本地与上次同步值不同的字段按差异合并回写存储（首次调用即迁移：
    /// lastSynced 为空，已存在的显式值整体迁入；冲突时重快照重试一次）。
    private func push() async {
        guard !applying else { return }
        var changed: [String: JSONValue] = [:]
        for field in fields {
            guard field.isPresent(), let value = field.read(), value != lastSynced[field.shortKey]
            else { continue }
            changed[field.shortKey] = value
        }
        guard !changed.isEmpty else { return }
        for _ in 0..<2 {
            guard let snapshot = try? await access.snapshot(as: route),
                  case .object(var merged) = snapshot.values
            else { return }
            for (key, value) in changed { merged[key] = value }
            do {
                let revision = try await access.update(
                    expectedRevision: snapshot.revision,
                    values: .object(merged),
                    for: route
                )
                lastSynced = merged
                lastRevision = revision
                lastPullAt = Date()
                return
            } catch {
                continue
            }
        }
    }
}
