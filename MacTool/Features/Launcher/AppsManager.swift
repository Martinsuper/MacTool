//  AppsManager.swift
//  MacTool
//  启动器应用列表的单一数据源。SwiftUI 迁移后:
//  - 用 @Observable 取代 KVO(selectedApps 变化自动驱动 SwiftUI List)。
//  - apps.json 仍持久化应用 URL/名称/顺序;快捷键由 KeyboardShortcuts 管理。
//  - 增删移动后重新注册热键(见 LauncherController.registerAppShortcuts)。

import Foundation
import Observation
import KeyboardShortcuts
import OSLog

@MainActor
@Observable
final class AppsManager {

    static let manager = AppsManager()

    private(set) var selectedApps = [AppModel]()

    // 路径只依赖 bundle 名与固定目录, 一次会话内不变: 用 lazy 缓存, 避免每次
    // add/delete/move/load/persist 都重复 NSSearchPath + 读 infoDictionary + fileExists。
    // 目录创建的副作用在首次求值时执行一次即可。
    @ObservationIgnored
    private lazy var selectedAppsFilePath: String = {
        let dir = NSSearchPathForDirectoriesInDomains(.applicationSupportDirectory, .userDomainMask, true).first
        let key = kCFBundleNameKey as String

        guard let appSupportDir = dir, let appName = Bundle.main.infoDictionary![key] as? String else {
            return ""
        }

        let appDir = appSupportDir.appendingPathComponent(appName)
        if !FileManager.default.fileExists(atPath: appDir) {
            _ = try? FileManager.default.createDirectory(atPath: appDir, withIntermediateDirectories: true)
        }
        return appDir.appendingPathComponent("apps.json")
    }()

    /// 一次性把启动器配置从旧的 Thor/ 目录搬到 MacTool/ 目录。
    /// 幂等:新文件已存在或旧文件不存在则无操作。必须在 loadApps 前调用。
    private func migrateLegacyAppsFileIfNeeded() {
        let fm = FileManager.default
        guard let appSupportDir = NSSearchPathForDirectoriesInDomains(
            .applicationSupportDirectory, .userDomainMask, true).first,
              let appName = Bundle.main.infoDictionary![kCFBundleNameKey as String] as? String else {
            return
        }
        let newDir = appSupportDir.appendingPathComponent(appName)
        let newPath = newDir.appendingPathComponent("apps.json")
        let legacyPath = appSupportDir.appendingPathComponent("Thor").appendingPathComponent("apps.json")

        guard !fm.fileExists(atPath: newPath), fm.fileExists(atPath: legacyPath) else { return }
        try? fm.createDirectory(atPath: newDir, withIntermediateDirectories: true)
        try? fm.copyItem(atPath: legacyPath, toPath: newPath)
    }

    init() {
        migrateLegacyAppsFileIfNeeded()
        loadApps(from: selectedAppsFilePath)
    }

    // MARK: Actions

    /// 添加一个应用(若已存在则忽略)。快捷键随后由用户在列表行内录制。
    func add(_ app: AppModel) {
        guard !selectedApps.contains(where: { $0 == app }) else { return }
        selectedApps.append(app)
        persistAndReregister()
    }

    func delete(_ index: Int) {
        guard selectedApps.indices.contains(index) else { return }
        let app = selectedApps.remove(at: index)
        // 清除该应用遗留的热键绑定,避免孤立注册。
        KeyboardShortcuts.disable(app.shortcutName)
        KeyboardShortcuts.setShortcut(nil, for: app.shortcutName)
        persistAndReregister()
    }

    func delete(_ app: AppModel) {
        guard let index = selectedApps.firstIndex(where: { $0 == app }) else { return }
        delete(index)
    }

    /// SwiftUI List 的 .onMove 拖拽排序。
    func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        selectedApps.move(fromOffsets: source, toOffset: destination)
        _ = saveData(to: selectedAppsFilePath)
    }

    func loadApps(from path: String) {
        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            if let apps = try JSONSerialization.jsonObject(with: data) as? [[String: String]] {
                selectedApps = apps.compactMap { AppModel(jsonValue: $0) }
            }
            // 不在加载后立即回写: 数据未变, 冷启动路径上多一次主线程 JSON 序列化 + 原子写盘纯属浪费。
            // 增删/排序都各自 persist, 无需在此保存。
        } catch {
            if #available(macOS 11.0, *) {
                LauncherLog.app.error("can't load with err: \(error.localizedDescription), path: \(path)")
            }
        }
    }

    @discardableResult
    func saveData(to path: String) -> Bool {
        do {
            let apps = selectedApps.map { $0.encodeToJSONValue() }
            let encoded = try JSONSerialization.data(withJSONObject: apps, options: [.prettyPrinted, .sortedKeys])
            try encoded.write(to: URL(fileURLWithPath: path), options: [.atomic])
            return true
        } catch {
            if #available(macOS 11.0, *) {
                LauncherLog.app.error("can't save with err: \(error.localizedDescription), path: \(path)")
            }
            return false
        }
    }

    private func persistAndReregister() {
        if saveData(to: selectedAppsFilePath) {
            LauncherController.shared?.registerAppShortcuts()
        }
    }
}
