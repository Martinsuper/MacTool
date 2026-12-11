import Foundation
import NativeFeatureContracts
import PluginSDK

/// 剪贴板标量设置双向同步：宿主设置存储（声明式表单读写）↔ 本进程
/// UserDefaults（既有全部读取路径与插件设置窗口的 @AppStorage 不变）。
/// - 宿主侧编辑经 revision 变化感知后镜像进 UserDefaults，并回调控制器
///   刷新轮询间隔与保留策略；
/// - 插件窗口编辑经 UserDefaults 变更通知去抖后按差异合并回写存储；
/// - 首次启动把 UserDefaults 中已存在的显式值一次性迁移进存储，
///   此后存储为准、UserDefaults 为镜像。快捷键/规则/固定/短语/导入导出/
///   清空等非标量项不在同步范围（仍走插件窗口）。
@MainActor
final class ClipboardSettingsSync {
    enum Kind {
        case bool, number, integer, string
    }

    struct Field {
        let shortKey: String
        let defaultsKey: String
        let kind: Kind
    }

    /// 声明字段：短键（存储/表单）→ UserDefaults 键（与控制器现行键一致）。
    static let fields: [Field] = [
        Field(shortKey: "pauseRecording", defaultsKey: "ignoreEvents", kind: .bool),
        Field(shortKey: "pasteByDefault", defaultsKey: "pasteByDefault", kind: .bool),
        Field(shortKey: "pasteSequenceInterval", defaultsKey: "mactool.clipboard.pasteSequenceInterval", kind: .number),
        Field(shortKey: "checkInterval", defaultsKey: "clipboardCheckInterval", kind: .number),
        Field(shortKey: "historySize", defaultsKey: "historySize", kind: .integer),
        Field(shortKey: "retentionDays", defaultsKey: "mactool.clipboard.retention", kind: .integer),
        Field(shortKey: "clearOnQuit", defaultsKey: "clearOnQuit", kind: .bool),
        Field(shortKey: "clearSystemClipboard", defaultsKey: "clearSystemClipboard", kind: .bool),
        Field(shortKey: "onlyRecordListedApps", defaultsKey: "ignoreAllAppsExceptListed", kind: .bool),
        Field(shortKey: "popupPosition", defaultsKey: "popupPosition", kind: .string),
        Field(shortKey: "compactCount", defaultsKey: "mactool.clipboard.compactCount", kind: .integer)
    ]

    private let access: any SettingsAccess
    private let route: SettingsRoute
    private let defaults: UserDefaults
    private weak var controller: ClipboardController?
    private var lastSynced: [String: JSONValue] = [:]
    private var lastRevision: Int64 = -1
    private var lastPullAt = Date.distantPast
    private var applying = false
    private var pushTask: Task<Void, Never>?
    private var observer: NSObjectProtocol?

    init(access: any SettingsAccess, defaults: UserDefaults = .standard) throws {
        self.access = access
        self.route = try SettingsRoute(NativeFeatureCatalog.clipboardSettingsRouteRaw)
        self.defaults = defaults
    }

    func start(controller: ClipboardController) async {
        self.controller = controller
        await push()
        await pullFromStore(force: true)
        observer = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: defaults, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in await self?.pushDebounced() }
        }
    }

    func stop() {
        if let observer {
            NotificationCenter.default.removeObserver(observer)
            self.observer = nil
        }
        pushTask?.cancel()
        pushTask = nil
    }

    /// 轮询节流拉取（控制器每轮询周期调用，内部 2 秒节流）。
    func syncFromStoreThrottled() async {
        guard Date().timeIntervalSince(lastPullAt) >= 2 else { return }
        await pullFromStore(force: false)
    }

    private func pullFromStore(force: Bool) async {
        lastPullAt = Date()
        guard let snapshot = try? await access.snapshot(as: route) else { return }
        guard force || snapshot.revision != lastRevision else { return }
        guard case .object(let values) = snapshot.values else { return }
        applying = true
        for field in Self.fields {
            if let value = values[field.shortKey] {
                writeDefaults(field, value)
            }
        }
        applying = false
        lastSynced = values
        lastRevision = snapshot.revision
        controller?.settingsDidChangeFromStore()
    }

    private func pushDebounced() async {
        guard !applying else { return }
        pushTask?.cancel()
        pushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            await self?.push()
        }
    }

    /// 把 UserDefaults 中与上次同步值不同的字段按差异合并回写存储
    /// （首次调用即迁移：lastSynced 为空，已存在的显式值整体迁入）。
    private func push() async {
        guard !applying else { return }
        var changed: [String: JSONValue] = [:]
        for field in Self.fields {
            guard defaults.object(forKey: field.defaultsKey) != nil,
                  let value = readDefaults(field), value != lastSynced[field.shortKey]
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

    private func readDefaults(_ field: Field) -> JSONValue? {
        switch field.kind {
        case .bool:
            return .bool(defaults.bool(forKey: field.defaultsKey))
        case .number:
            return (try? JSONNumber(defaults.double(forKey: field.defaultsKey))).map(JSONValue.number)
        case .integer:
            return .number(.int(Int64(defaults.integer(forKey: field.defaultsKey))))
        case .string:
            guard let value = defaults.string(forKey: field.defaultsKey) else { return nil }
            return .string(value)
        }
    }

    private func writeDefaults(_ field: Field, _ value: JSONValue) {
        switch field.kind {
        case .bool:
            if case .bool(let bool) = value { defaults.set(bool, forKey: field.defaultsKey) }
        case .number:
            if case .number(let number) = value { defaults.set(number.doubleValue, forKey: field.defaultsKey) }
        case .integer:
            if case .number(let number) = value, let intValue = number.intValue {
                defaults.set(Int(intValue), forKey: field.defaultsKey)
            }
        case .string:
            if case .string(let string) = value { defaults.set(string, forKey: field.defaultsKey) }
        }
    }
}
