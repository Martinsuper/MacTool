import Foundation
import PluginSDK

/// 截图宿主管理（manage 命令）：捕获快捷键与上传历史进宿主；
/// 服务商选择/凭据仍只在插件窗口（外发确认与钥匙串隔离）。
extension ScreenshotController {
    func manage(_ request: PluginManagementRequest) -> JSONValue {
        switch request.operation {
        case .describe:
            return descriptor().jsonValue
        case .action:
            return performAction(request.actionID)
        case .upsert:
            return PluginManagementDescriptor.failure("此列表不可编辑")
        case .remove:
            return remove(request)
        case .move:
            return PluginManagementDescriptor.failure("此列表不支持排序")
        case .setHotkey:
            return setHotkey(request)
        }
    }

    private func descriptor() -> PluginManagementDescriptor {
        PluginManagementDescriptor(
            status: [
                .init(key: "ocr", label: "识别服务",
                      value: ScreenshotOCR(rawValue: UserDefaults.standard.string(forKey: "ocr.provider") ?? "")
                        .map(\.label) ?? "Apple Vision"),
                .init(key: "uploader", label: "默认上传服务",
                      value: SCDefaults.defaultUploadProviderKind?.displayName ?? "未配置"),
                .init(key: "history", label: "上传历史", value: "\(UploadHistory.shared.records.count) 条"),
                .init(key: "permission", label: "屏幕录制权限",
                      value: AppPermissions.shared.screenRecording ? "已授予" : "未授予"),
            ],
            actions: [
                .init(key: "clearUploadHistory", title: "清除上传历史", destructive: true, needsConfirmation: true),
            ],
            hotkeys: [captureHotkeyItem()],
            lists: [uploadHistoryList()]
        )
    }

    private func captureHotkeyItem() -> PluginManagementHotkey {
        let shortcut = GlobalHotkeys.shared.shortcut(for: .screenshotCapture)
        return PluginManagementHotkey(
            key: "screenshotCapture", title: "截图快捷键", kind: "hotkey",
            label: shortcut?.label ?? "",
            value: PluginManagementSupport.hotkeyJSON(shortcut)
        )
    }

    private func uploadHistoryList() -> PluginManagementList {
        PluginManagementList(
            key: "uploadHistory", title: "上传历史",
            fields: [
                .init(key: "fileName", title: "文件名", kind: .string, readonly: true),
                .init(key: "provider", title: "服务商", kind: .string, readonly: true),
                .init(key: "url", title: "链接", kind: .string, readonly: true),
                .init(key: "byteCount", title: "大小（字节）", kind: .integer, readonly: true),
                .init(key: "createdAt", title: "时间", kind: .string, readonly: true),
            ],
            items: UploadHistory.shared.records.map { record in
                PluginManagementItem(id: record.id.uuidString, values: [
                    "fileName": .string(record.fileName),
                    "provider": .string(record.providerLabel),
                    "url": .string(record.url),
                    "byteCount": .number(.int(Int64(record.byteCount))),
                    "createdAt": .string(record.createdAt.formatted(date: .abbreviated, time: .shortened)),
                ])
            },
            canDelete: true, summaryKeys: ["fileName", "url"], emptyText: "还没有上传记录"
        )
    }

    private func performAction(_ id: String?) -> JSONValue {
        guard id == "clearUploadHistory" else {
            return PluginManagementDescriptor.failure("未知动作")
        }
        UploadHistory.shared.clear()
        return descriptor().jsonValue
    }

    private func remove(_ request: PluginManagementRequest) -> JSONValue {
        guard request.listID == "uploadHistory",
              let id = request.itemID.flatMap(UUID.init(uuidString:)) else {
            return PluginManagementDescriptor.failure("条目不存在")
        }
        UploadHistory.shared.remove(id)
        return descriptor().jsonValue
    }

    private func setHotkey(_ request: PluginManagementRequest) -> JSONValue {
        guard request.itemID == "screenshotCapture" else {
            return PluginManagementDescriptor.failure("未知快捷键")
        }
        guard let parsed = PluginManagementSupport.hotkey(from: request.hotkeyValue) else {
            return PluginManagementDescriptor.failure("快捷键格式不正确")
        }
        guard GlobalHotkeys.shared.setShortcut(parsed, for: .screenshotCapture) else {
            return PluginManagementDescriptor.failure("该快捷键已被使用或不适用")
        }
        return descriptor().jsonValue
    }
}
