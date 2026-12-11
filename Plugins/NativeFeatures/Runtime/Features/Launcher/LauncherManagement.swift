import Foundation
import PluginSDK

/// 启动器宿主管理（manage 命令）：应用列表 CRUD/排序与逐应用快捷键进宿主；
/// 数据仍归插件进程文件，宿主编辑经本命令同步落盘。
extension LauncherController {
    func manage(_ request: PluginManagementRequest) -> JSONValue {
        if let readError {
            return PluginManagementDescriptor.failure(readError)
        }
        switch request.operation {
        case .describe:
            return descriptor().jsonValue
        case .action:
            return PluginManagementDescriptor.failure("未知动作")
        case .upsert:
            return upsert(request)
        case .remove:
            return remove(request)
        case .move:
            return move(request)
        case .setHotkey:
            return setHotkey(request)
        }
    }

    private func descriptor() -> PluginManagementDescriptor {
        PluginManagementDescriptor(
            status: [
                .init(key: "count", label: "应用数", value: "\(targets.count)"),
                .init(key: "shortcuts", label: "快捷键",
                      value: UserDefaults.standard.bool(forKey: "EnableShortcut") ? "已启用" : "已关闭"),
                .init(key: "paused", label: "临时暂停", value: shortcutsPaused ? "暂停中" : "未暂停"),
            ],
            lists: [appsList()]
        )
    }

    private func appsList() -> PluginManagementList {
        PluginManagementList(
            key: "apps", title: "应用与快捷键",
            fields: [
                .init(key: "name", title: "名称", kind: .string, readonly: true),
                .init(key: "location", title: "应用路径", kind: .applicationPath, required: true),
                .init(key: "hotkey", title: "快捷键", kind: .hotkey),
            ],
            items: targets.map { target in
                PluginManagementItem(id: target.location.absoluteString, values: [
                    "name": .string(target.name),
                    "location": .string(target.location.path),
                    "hotkey": PluginManagementSupport.hotkeyJSON(
                        GlobalHotkeys.shared.shortcut(for: target.hotkey)
                    ),
                ])
            },
            canCreate: true, canUpdate: true, canDelete: true, canMove: true,
            createTitle: "添加应用…", summaryKeys: ["name", "location"], emptyText: "尚未添加应用"
        )
    }

    private func upsert(_ request: PluginManagementRequest) -> JSONValue {
        guard let listID = request.listID, listID == "apps" else {
            return PluginManagementDescriptor.failure("未知列表")
        }
        guard let path = PluginManagementSupport.string(request.itemValues["location"]),
              !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return PluginManagementDescriptor.failure("应用路径不能为空")
        }
        guard let parsedHotkey = PluginManagementSupport.hotkey(from: request.itemValues["hotkey"]) else {
            return PluginManagementDescriptor.failure("快捷键格式不正确")
        }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        operationError = nil
        // 位置变更视为替换：先移除旧条目再按新路径添加（名称由插件按应用包信息推导）。
        if let oldID = request.itemID,
           let existing = targets.first(where: { $0.location.absoluteString == oldID }),
           existing.location.standardizedFileURL != url {
            remove(existing)
        }
        let before = targets
        add([url])
        guard targets != before || targets.contains(where: { $0.location.standardizedFileURL == url }) else {
            return PluginManagementDescriptor.failure(operationError ?? "该路径不是可启动应用")
        }
        guard let target = targets.first(where: { $0.location.standardizedFileURL == url }) else {
            return PluginManagementDescriptor.failure("应用添加失败")
        }
        if parsedHotkey != GlobalHotkeys.shared.shortcut(for: target.hotkey),
           !GlobalHotkeys.shared.setShortcut(parsedHotkey, for: target.hotkey) {
            return PluginManagementDescriptor.failure("该快捷键已被使用或不适用")
        }
        if let operationError { return PluginManagementDescriptor.failure(operationError) }
        return descriptor().jsonValue
    }

    private func remove(_ request: PluginManagementRequest) -> JSONValue {
        guard request.listID == "apps",
              let target = targets.first(where: { $0.location.absoluteString == request.itemID }) else {
            return PluginManagementDescriptor.failure("条目不存在")
        }
        remove(target)
        if let operationError { return PluginManagementDescriptor.failure(operationError) }
        return descriptor().jsonValue
    }

    private func move(_ request: PluginManagementRequest) -> JSONValue {
        guard request.listID == "apps",
              let target = targets.first(where: { $0.location.absoluteString == request.itemID }) else {
            return PluginManagementDescriptor.failure("条目不存在")
        }
        move(target, by: request.direction < 0 ? -1 : 1)
        return descriptor().jsonValue
    }

    private func setHotkey(_ request: PluginManagementRequest) -> JSONValue {
        guard request.listID == "apps",
              let target = targets.first(where: { $0.location.absoluteString == request.itemID }),
              let parsed = PluginManagementSupport.hotkey(from: request.hotkeyValue) else {
            return PluginManagementDescriptor.failure("快捷键设置失败")
        }
        guard GlobalHotkeys.shared.setShortcut(parsed, for: target.hotkey) else {
            return PluginManagementDescriptor.failure("该快捷键已被使用或不适用")
        }
        return descriptor().jsonValue
    }
}
