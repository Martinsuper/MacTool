#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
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
        // 状态只留两个服务配置项（宿主页唯一可见处）：上传条数与列表标题计数重复，
        // 屏幕录制权限在宿主权限页集中呈现且此处不可操作，均不重复成卡。
        PluginManagementDescriptor(
            // 两项服务配置只在插件窗口（凭据在钥匙串）：opensSettings 标记由宿主
            // 在行尾呈现「去配置…」直达自有设置窗口（经清单 settings 命令）。
            status: [
                .init(key: "ocr", label: "识别服务",
                      value: ScreenshotOCR(rawValue: UserDefaults.standard.string(forKey: "ocr.provider") ?? "")
                        .map(\.label) ?? "Apple Vision",
                      opensSettings: true),
                .init(key: "uploader", label: "默认上传服务",
                      value: SCDefaults.defaultUploadProviderKind?.displayName ?? "未配置",
                      opensSettings: true)
            ],
            actions: [
                .init(key: "clearUploadHistory", title: "清除上传历史", destructive: true, needsConfirmation: true)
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
        // 仅摘要三键：大小/时间原不在摘要键内且无编辑入口（只读死字段），删之；
        // 副题取服务商与链接（链接长文本由行截断）。
        PluginManagementList(
            key: "uploadHistory", title: "上传历史",
            fields: [
                .init(key: "fileName", title: "文件名", kind: .string, readonly: true),
                .init(key: "provider", title: "服务商", kind: .string, readonly: true),
                .init(key: "url", title: "链接", kind: .string, readonly: true)
            ],
            items: UploadHistory.shared.records.map { record in
                PluginManagementItem(id: record.id.uuidString, values: [
                    "fileName": .string(record.fileName),
                    "provider": .string(record.providerLabel),
                    "url": .string(record.url)
                ])
            },
            canDelete: true, summaryKeys: ["fileName", "provider", "url"], emptyText: "还没有上传记录",
            urlKey: "url"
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

#endif
