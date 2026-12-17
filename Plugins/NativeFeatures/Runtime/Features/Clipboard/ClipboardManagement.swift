#if MACTOOL_FEATURE_CLIPBOARD || MACTOOL_UI_TEST_HOST
import Foundation
import PluginSDK

/// 剪贴板宿主管理（manage 命令）：固定项、集合、快捷短语、排除规则与存储类型
/// 经通用列表进宿主；导入导出仍在插件进程呈现面板/警告（动作异步打开窗口）。
extension ClipboardController {
    func manage(_ request: PluginManagementRequest) -> JSONValue {
        guard library != nil else {
            return PluginManagementDescriptor.failure(recoveryError ?? "剪贴板历史不可用")
        }
        switch request.operation {
        case .describe:
            return descriptor().jsonValue
        case .action:
            return performAction(request.actionID)
        case .upsert:
            return upsert(request)
        case .remove:
            return remove(request)
        case .move:
            return PluginManagementDescriptor.failure("此列表不支持排序")
        case .setHotkey:
            return setHotkey(request)
        }
    }

    private func descriptor() -> PluginManagementDescriptor {
        let pinned = entries.filter(\.pinned)
        let types = Set(preferences.stringArray(forKey: "mactool.clipboard.types")
            ?? ClipEntry.Kind.allCases.map(\.rawValue))
        // 首页只保留高频表单与快捷键，不再渲染状态卡（条数、数据库大小等
        // 信息与列表标题/管理动作重复，白占首屏空间）。
        return PluginManagementDescriptor(
            status: [],
            actions: [],
            hotkeys: [popupHotkeyItem()],
            lists: [pinsList(pinned), collectionsList(), phrasesList(), storageTypesList(types)]
        )
    }

    private func popupHotkeyItem() -> PluginManagementHotkey {
        let shortcut = GlobalHotkeys.shared.shortcut(for: .clipboardHistory)
        return PluginManagementHotkey(
            key: "popup", title: "唤出快捷键", kind: "hotkey",
            label: shortcut?.label ?? "",
            value: PluginManagementSupport.hotkeyJSON(shortcut)
        )
    }

    private func pinsList(_ pinned: [ClipEntry]) -> PluginManagementList {
        // 无编辑入口（只可取消固定）：仅摘要三键参与呈现，时间字段不定义避免死字段。
        PluginManagementList(
            key: "pins", title: "已固定项",
            fields: [
                .init(key: "title", title: "内容摘要", kind: .string, readonly: true),
                .init(key: "source", title: "来源应用", kind: .string, readonly: true),
                .init(key: "kind", title: "类型", kind: .string, readonly: true)
            ],
            items: pinned.map { entry in
                PluginManagementItem(id: entry.id, values: [
                    "title": .string(entry.title),
                    "source": .string(entry.source),
                    "kind": .string(entry.kind.name)
                ])
            },
            canDelete: true, deleteTitle: "取消固定",
            summaryKeys: ["title", "source", "kind"], emptyText: "暂无固定项"
        )
    }

    private func collectionsList() -> PluginManagementList {
        PluginManagementList(
            key: "collections", title: "集合",
            fields: [.init(key: "name", title: "名称", kind: .string, required: true)],
            items: collections.map {
                PluginManagementItem(id: $0.id, values: ["name": .string($0.name)])
            },
            canCreate: true, canUpdate: true, canDelete: true,
            createTitle: "创建集合…", summaryKeys: ["name"], emptyText: "暂无集合"
        )
    }

    private func phrasesList() -> PluginManagementList {
        PluginManagementList(
            key: "phrases", title: "快捷短语",
            fields: [
                .init(key: "trigger", title: "触发词", kind: .string, required: true),
                .init(
                    key: "values", title: "候选内容", kind: .stringArray,
                    required: true, placeholder: "每行一项"
                )
            ],
            items: phrases.map { phrase in
                PluginManagementItem(id: phrase.id, values: [
                    "trigger": .string(phrase.trigger),
                    "values": .array(phrase.values.map { .string($0) })
                ])
            },
            canCreate: true, canUpdate: true, canDelete: true,
            createTitle: "添加快捷短语…", summaryKeys: ["trigger", "values"], emptyText: "暂无快捷短语"
        )
    }

    private func storageTypesList(_ types: Set<String>) -> PluginManagementList {
        PluginManagementList(
            key: "storageTypes", title: "保留内容类型",
            fields: ClipEntry.Kind.allCases.map {
                .init(key: $0.rawValue, title: "保留\($0.name)", kind: .bool)
            },
            items: [PluginManagementItem(id: "types", values: Dictionary(
                uniqueKeysWithValues: ClipEntry.Kind.allCases.map { ($0.rawValue, JSONValue.bool(types.contains($0.rawValue))) }
            ))],
            canUpdate: true, summaryKeys: ["text"]
        )
    }

    // MARK: - 操作处理

    private func performAction(_ id: String?) -> JSONValue {
        operationError = nil
        switch id {
        case "exportHistory":
            DispatchQueue.main.async { [weak self] in self?.exportHistory() }
            return descriptor().jsonValue(message: "已打开导出窗口，请在插件窗口完成导出。")
        case "importHistory":
            DispatchQueue.main.async { [weak self] in self?.importHistory() }
            return descriptor().jsonValue(message: "已打开导入窗口，请在插件窗口完成导入。")
        case "revealDatabase":
            revealFiles()
            return descriptor().jsonValue
        case "clearUnpinned":
            clear(includePinned: false)
        case "clearAll":
            clear(includePinned: true)
        default:
            return PluginManagementDescriptor.failure("未知动作")
        }
        if let operationError { return PluginManagementDescriptor.failure(operationError) }
        return descriptor().jsonValue
    }

    private func upsert(_ request: PluginManagementRequest) -> JSONValue {
        operationError = nil
        switch request.listID {
        case "collections":
            guard let name = PluginManagementSupport.string(request.itemValues["name"])?
                .trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
                return PluginManagementDescriptor.failure("集合名称不能为空")
            }
            updateCollection(id: request.itemID ?? UUID().uuidString, name: name)
        case "phrases":
            guard let trigger = PluginManagementSupport.string(request.itemValues["trigger"]),
                  let values = PluginManagementSupport.strings(request.itemValues["values"]) else {
                return PluginManagementDescriptor.failure("快捷短语字段不完整")
            }
            let phrase = ClipPhrase(id: request.itemID ?? UUID().uuidString, trigger: trigger, values: values)
            guard savePhrase(phrase) else {
                return PluginManagementDescriptor.failure(operationError ?? "快捷短语保存失败")
            }
            return descriptor().jsonValue
        case "storageTypes":
            let selected = ClipEntry.Kind.allCases.filter {
                PluginManagementSupport.bool(request.itemValues[$0.rawValue]) ?? false
            }.map(\.rawValue)
            preferences.set(selected, forKey: "mactool.clipboard.types")
            return descriptor().jsonValue
        default:
            return PluginManagementDescriptor.failure("未知列表")
        }
        if let operationError { return PluginManagementDescriptor.failure(operationError) }
        return descriptor().jsonValue
    }

    private func remove(_ request: PluginManagementRequest) -> JSONValue {
        operationError = nil
        switch request.listID {
        case "pins":
            guard let entry = entries.first(where: { $0.id == request.itemID }) else {
                return PluginManagementDescriptor.failure("条目不存在")
            }
            pin(entry)
        case "collections":
            guard let collection = collections.first(where: { $0.id == request.itemID }) else {
                return PluginManagementDescriptor.failure("条目不存在")
            }
            deleteCollection(collection)
        case "phrases":
            guard let phrase = phrases.first(where: { $0.id == request.itemID }) else {
                return PluginManagementDescriptor.failure("条目不存在")
            }
            deletePhrase(phrase)
        default:
            return PluginManagementDescriptor.failure("未知列表")
        }
        if let operationError { return PluginManagementDescriptor.failure(operationError) }
        return descriptor().jsonValue
    }

    private func setHotkey(_ request: PluginManagementRequest) -> JSONValue {
        guard request.itemID == "popup" else {
            return PluginManagementDescriptor.failure("未知快捷键")
        }
        guard let parsed = PluginManagementSupport.hotkey(from: request.hotkeyValue) else {
            return PluginManagementDescriptor.failure("快捷键格式不正确")
        }
        guard GlobalHotkeys.shared.setShortcut(parsed, for: .clipboardHistory) else {
            return PluginManagementDescriptor.failure("该快捷键已被使用或不适用")
        }
        return descriptor().jsonValue
    }
}

#endif
