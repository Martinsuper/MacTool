#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
import Foundation
import PluginSDK

/// 截图宿主管理（manage 命令）：捕获快捷键、上传历史与服务配置（识别/翻译/上传）
/// 全部进宿主；凭据仍只落在插件进程的钥匙串，宿主描述只回传空串占位，
/// 保存时留空表示保持不变。
extension ScreenshotController {
    func manage(_ request: PluginManagementRequest) -> JSONValue {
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
        PluginManagementDescriptor(
            actions: [
                .init(key: "clearUploadHistory", title: "清除上传历史", destructive: true, needsConfirmation: true)
            ],
            hotkeys: [captureHotkeyItem()],
            lists: [ocrProviderList(), translationProvidersList(), uploadProvidersList(), uploadHistoryList()]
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

    // MARK: - 服务配置列表（自插件设置窗口迁入）

    private func textField(
        _ key: String, _ title: String,
        visibleWhen: PluginManagementVisibleWhen? = nil,
        secret: Bool = false, placeholder: String? = nil
    ) -> PluginManagementField {
        PluginManagementField(
            key: key, title: title, kind: .string, visibleWhen: visibleWhen,
            isSecret: secret, placeholder: secret ? "留空保持不变" : placeholder
        )
    }

    private func ocrProviderList() -> PluginManagementList {
        let selected = ScreenshotOCR.selected
        let config = (try? selected.settings.load()) ?? [:]
        let cloudProviders = ScreenshotOCR.allCases.filter { $0 != .apple }.map { JSONValue.string($0.rawValue) }
        return PluginManagementList(
            key: "ocr", title: "文字识别",
            fields: [
                .init(
                    key: "provider", title: "识别服务", kind: .enumeration, required: true,
                    enumValues: ScreenshotOCR.allCases.map { .string($0.rawValue) },
                    enumTitles: Dictionary(
                        uniqueKeysWithValues: ScreenshotOCR.allCases.map { ($0.rawValue, $0.label) }
                    )
                ),
                textField(
                    "endpoint", "接口地址",
                    visibleWhen: .init(field: "provider", equalsValues: [
                        .string(ScreenshotOCR.openAICompatible.rawValue),
                        .string(ScreenshotOCR.ollama.rawValue),
                        .string(ScreenshotOCR.azure.rawValue)
                    ]),
                    placeholder: "留空使用默认地址"
                ),
                textField(
                    "model", "模型",
                    visibleWhen: .init(field: "provider", equalsValues: [
                        .string(ScreenshotOCR.openAICompatible.rawValue),
                        .string(ScreenshotOCR.ollama.rawValue)
                    ])
                ),
                textField(
                    "apiKey", "API Key",
                    visibleWhen: .init(field: "provider", equalsValues: cloudProviders),
                    secret: true
                ),
                textField(
                    "secretKey", "Secret Key",
                    visibleWhen: .init(field: "provider", equalsValues: [
                        .string(ScreenshotOCR.baidu.rawValue),
                        .string(ScreenshotOCR.tencent.rawValue)
                    ]),
                    secret: true
                ),
                textField(
                    "region", "地域",
                    visibleWhen: .init(field: "provider", equals: .string(ScreenshotOCR.tencent.rawValue))
                )
            ],
            items: [PluginManagementItem(id: "ocr", values: [
                "provider": .string(selected.rawValue),
                "endpoint": .string(config["endpoint"] ?? selected.defaultAddress),
                "model": .string(config["model"] ?? ""),
                "apiKey": .string(""),
                "secretKey": .string(""),
                "region": .string(config["region"] ?? "ap-guangzhou")
            ])],
            canUpdate: true, summaryKeys: ["provider"], emptyText: "未配置",
            confirmMessage: "选择云端识别后，截图图片会发送到对应服务。"
        )
    }

    private func translationProvidersList() -> PluginManagementList {
        let providers = ScreenshotTranslation.allCases.filter { $0 != .apple }
        return PluginManagementList(
            key: "translation", title: "翻译服务",
            fields: [
                .init(key: "name", title: "服务", kind: .string, readonly: true),
                .init(key: "state", title: "状态", kind: .string, readonly: true),
                .init(key: "enabled", title: "启用", kind: .bool),
                textField("endpoint", "接口地址", placeholder: "留空使用默认地址"),
                textField("model", "模型"),
                textField("apiKey", "API Key", secret: true)
            ],
            items: providers.map { provider in
                let config = (try? provider.settings.load()) ?? [:]
                return PluginManagementItem(id: "translation.\(provider.rawValue)", values: [
                    "name": .string(provider.label),
                    "state": .string(provider.enabled ? "已启用" : "未启用"),
                    "enabled": .bool(provider.enabled),
                    "endpoint": .string(config["endpoint"] ?? provider.defaultAddress),
                    "model": .string(config["model"] ?? provider.defaultModel),
                    "apiKey": .string("")
                ])
            },
            canUpdate: true, summaryKeys: ["name", "state"], emptyText: "暂无翻译服务",
            confirmMessage: "启用云端翻译后，选中的文本会发送到对应服务。"
        )
    }

    /// 上传服务配置字段：各服务商字段并集，按 `kind` 值显隐；秘密字段只以占位呈现。
    private func uploadConfigFields() -> [PluginManagementField] {
        var order: [String] = []
        var titles: [String: String] = [:]
        var secrets: Set<String> = []
        var kinds: [String: [JSONValue]] = [:]
        for provider in ScreenshotUpload.allCases {
            for field in provider.fields {
                if titles[field.id] == nil {
                    order.append(field.id)
                    titles[field.id] = field.label
                }
                if field.secret { secrets.insert(field.id) }
                kinds[field.id, default: []].append(.string(provider.rawValue))
            }
        }
        return order.map { id in
            PluginManagementField(
                key: id, title: titles[id] ?? id, kind: .string,
                visibleWhen: PluginManagementVisibleWhen(field: "kind", equalsValues: kinds[id] ?? []),
                isSecret: secrets.contains(id),
                placeholder: secrets.contains(id) ? "留空保持不变" : nil
            )
        }
    }

    private func uploadProvidersList() -> PluginManagementList {
        PluginManagementList(
            key: "upload", title: "上传服务",
            fields: [
                .init(key: "name", title: "服务", kind: .string, readonly: true),
                .init(key: "state", title: "状态", kind: .string, readonly: true),
                .init(key: "kind", title: "类型", kind: .string, readonly: true),
                .init(key: "enabled", title: "启用", kind: .bool)
            ] + uploadConfigFields(),
            items: ScreenshotUpload.allCases.map { provider in
                let config = (try? provider.settings.load()) ?? [:]
                var values: [String: JSONValue] = [
                    "name": .string(provider.label),
                    "state": .string(provider.isEnabled ? "已启用" : "未启用"),
                    "kind": .string(provider.rawValue),
                    "enabled": .bool(provider.isEnabled)
                ]
                for field in provider.fields {
                    values[field.id] = .string(field.secret ? "" : (config[field.id] ?? ""))
                }
                return PluginManagementItem(id: "upload.\(provider.rawValue)", values: values)
            },
            canUpdate: true, summaryKeys: ["name", "state"], emptyText: "暂无上传服务",
            confirmMessage: "上传时图片或文件会发送到对应云存储。"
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

    // MARK: - 服务配置写入

    /// 合并字段：非秘密字段空串表示清除，秘密字段空串表示保持已存值。
    private func merge(
        _ config: inout [String: String],
        from values: [String: JSONValue],
        keys: [String],
        secretKeys: Set<String> = []
    ) {
        for key in keys {
            guard let raw = PluginManagementSupport.string(values[key]) else { continue }
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if secretKeys.contains(key) {
                if !text.isEmpty { config[key] = text }
            } else if text.isEmpty {
                config.removeValue(forKey: key)
            } else {
                config[key] = text
            }
        }
    }

    private func save(
        _ settings: SecureProviderSettings, _ config: [String: String]
    ) -> String? {
        do {
            try settings.save(config)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private func upsertOCR(_ values: [String: JSONValue]) -> JSONValue {
        guard let raw = PluginManagementSupport.string(values["provider"]),
              let provider = ScreenshotOCR(rawValue: raw) else {
            return PluginManagementDescriptor.failure("识别服务不合法")
        }
        guard provider != .apple else {
            UserDefaults.standard.set(provider.rawValue, forKey: "ocr.provider")
            return descriptor().jsonValue
        }
        var config = (try? provider.settings.load()) ?? [:]
        merge(&config, from: values, keys: ["apiKey", "secretKey"], secretKeys: ["apiKey", "secretKey"])
        switch provider {
        case .openAICompatible, .ollama:
            merge(&config, from: values, keys: ["endpoint", "model"])
            if (config["model"] ?? "").isEmpty {
                return PluginManagementDescriptor.failure("请填写模型")
            }
        case .azure:
            merge(&config, from: values, keys: ["endpoint"])
        case .tencent:
            merge(&config, from: values, keys: ["region"])
        default:
            break
        }
        let needsSecret = provider != .ollama
        if needsSecret, (config["apiKey"] ?? "").isEmpty {
            return PluginManagementDescriptor.failure("请填写 API Key")
        }
        if [ScreenshotOCR.baidu, ScreenshotOCR.tencent].contains(provider), (config["secretKey"] ?? "").isEmpty {
            return PluginManagementDescriptor.failure("请填写 Secret Key")
        }
        if let problem = save(provider.settings, config) {
            return PluginManagementDescriptor.failure(problem)
        }
        UserDefaults.standard.set(provider.rawValue, forKey: "ocr.provider")
        return descriptor().jsonValue
    }

    private func upsertTranslation(_ provider: ScreenshotTranslation, _ values: [String: JSONValue]) -> JSONValue {
        var config = (try? provider.settings.load()) ?? [:]
        merge(&config, from: values, keys: ["endpoint", "model", "apiKey"], secretKeys: ["apiKey"])
        if provider != .custom, (config["apiKey"] ?? "").isEmpty {
            return PluginManagementDescriptor.failure("请填写 API Key")
        }
        if let problem = save(provider.settings, config) {
            return PluginManagementDescriptor.failure(problem)
        }
        if let enabled = PluginManagementSupport.bool(values["enabled"]) {
            UserDefaults.standard.set(enabled, forKey: "translation.\(provider.rawValue).enabled")
        }
        return descriptor().jsonValue
    }

    private func upsertUpload(_ provider: ScreenshotUpload, _ values: [String: JSONValue]) -> JSONValue {
        var config = (try? provider.settings.load()) ?? [:]
        let secretKeys = Set(provider.fields.filter(\.secret).map(\.id))
        merge(&config, from: values, keys: provider.fields.map(\.id), secretKeys: secretKeys)
        let missing = provider.fields.filter(\.required)
            .filter { (config[$0.id] ?? "").isEmpty }
            .map(\.label)
        if !missing.isEmpty {
            return PluginManagementDescriptor.failure("请填写：\(missing.joined(separator: "、"))")
        }
        if let problem = save(provider.settings, config) {
            return PluginManagementDescriptor.failure(problem)
        }
        if let enabled = PluginManagementSupport.bool(values["enabled"]) {
            UserDefaults.standard.set(enabled, forKey: "uploader.\(provider.rawValue).enabled")
        }
        return descriptor().jsonValue
    }

    private func upsert(_ request: PluginManagementRequest) -> JSONValue {
        switch request.listID {
        case "ocr":
            return upsertOCR(request.itemValues)
        case "translation":
            guard let id = request.itemID, id.hasPrefix("translation."),
                  let provider = ScreenshotTranslation(rawValue: String(id.dropFirst("translation.".count))),
                  provider != .apple else {
                return PluginManagementDescriptor.failure("翻译服务不存在")
            }
            return upsertTranslation(provider, request.itemValues)
        case "upload":
            guard let id = request.itemID, id.hasPrefix("upload."),
                  let provider = ScreenshotUpload(rawValue: String(id.dropFirst("upload.".count))) else {
                return PluginManagementDescriptor.failure("上传服务不存在")
            }
            return upsertUpload(provider, request.itemValues)
        default:
            return PluginManagementDescriptor.failure("此列表不可编辑")
        }
    }

    // MARK: - 动作与历史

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
