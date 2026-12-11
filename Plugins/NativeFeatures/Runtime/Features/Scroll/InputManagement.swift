#if MACTOOL_FEATURE_SCROLL || MACTOOL_UI_TEST_HOST
import ApplicationServices
import Foundation
import PluginSDK

/// 输入增强宿主管理（manage 命令）：按键绑定规则进宿主通用列表编辑器；
/// 触发/输出键经宿主录制器以 InputChord 编码回传，配置仍归插件进程整份持久化。
extension ScrollController {
    func manage(_ request: PluginManagementRequest) -> JSONValue {
        switch request.operation {
        case .describe:
            return descriptor().jsonValue
        case .action:
            return performAction(request.actionID)
        case .upsert:
            return upsert(request)
        case .remove:
            guard request.listID == "rules",
                  let id = request.itemID.flatMap(UUID.init(uuidString:)) else {
                return PluginManagementDescriptor.failure("条目不存在")
            }
            settings.configuration.rules.removeAll { $0.id == id }
            return descriptor().jsonValue
        case .move:
            return PluginManagementDescriptor.failure("此列表不支持排序")
        case .setHotkey:
            return PluginManagementDescriptor.failure("未知快捷键")
        }
    }

    private func descriptor() -> PluginManagementDescriptor {
        let status = InputMonitorStatus(
            tapActive: tapActive, enabled: isEnabled,
            accessibility: AXIsProcessTrusted(),
            creationFailed: AppPermissions.shared.inputListenerFailed
        )
        // 状态只留输入监听：绑定条数与列表标题计数重复。
        return PluginManagementDescriptor(
            status: [
                .init(key: "state", label: "输入监听", value: status.title),
            ],
            actions: [.init(key: "reconnect", title: "重新启用输入监听")],
            lists: [rulesList()]
        )
    }

    private func rulesList() -> PluginManagementList {
        let actions = InputAction.allCases.map { JSONValue.string($0.rawValue) }
        let titles = Dictionary(uniqueKeysWithValues: InputAction.allCases.map { ($0.rawValue, $0.label) })
        return PluginManagementList(
            key: "rules", title: "按键绑定",
            fields: [
                .init(key: "trigger", title: "触发键", kind: .inputChord),
                .init(key: "action", title: "动作", kind: .enumeration, required: true,
                      enumValues: actions, enumTitles: titles),
                // 显隐与旧窗编辑器一致：输出键仅自定义快捷键、路径仅打开/脚本、参数仅脚本。
                .init(key: "output", title: "输出快捷键", kind: .inputChord,
                      visibleWhen: .init(field: "action", equals: .string("shortcut"))),
                .init(key: "path", title: "文件绝对路径", kind: .string,
                      visibleWhen: .init(field: "action", equalsValues: [.string("open"), .string("script")])),
                .init(key: "arguments", title: "参数（每行一项）", kind: .stringArray,
                      visibleWhen: .init(field: "action", equals: .string("script"))),
                .init(key: "enabled", title: "启用", kind: .bool),
            ],
            items: settings.configuration.rules.map { rule in
                PluginManagementItem(id: rule.id.uuidString, values: [
                    "trigger": PluginManagementSupport.chordJSON(rule.trigger),
                    "action": .string(rule.action.rawValue),
                    "output": PluginManagementSupport.chordJSON(rule.output),
                    "path": .string(rule.path),
                    "arguments": .array(rule.arguments.map { .string($0) }),
                    "enabled": .bool(rule.enabled),
                ])
            },
            canCreate: true, canUpdate: true, canDelete: true,
            createTitle: "添加按键绑定", summaryKeys: ["trigger", "action"], emptyText: "暂无按键绑定"
        )
    }

    private func performAction(_ id: String?) -> JSONValue {
        guard id == "reconnect" else {
            return PluginManagementDescriptor.failure("未知动作")
        }
        AppPermissions.shared.refresh()
        reconnect()
        return descriptor().jsonValue(message: "已尝试重新启用输入监听。")
    }

    private func upsert(_ request: PluginManagementRequest) -> JSONValue {
        guard request.listID == "rules" else {
            return PluginManagementDescriptor.failure("未知列表")
        }
        guard let parsedTrigger = PluginManagementSupport.chord(from: request.itemValues["trigger"]),
              let parsedOutput = PluginManagementSupport.chord(from: request.itemValues["output"]),
              let actionRaw = PluginManagementSupport.string(request.itemValues["action"]),
              let action = InputAction(rawValue: actionRaw) else {
            return PluginManagementDescriptor.failure("绑定字段格式不正确")
        }
        var rule = InputRule()
        rule.id = request.itemID.flatMap(UUID.init(uuidString:)) ?? UUID()
        rule.trigger = parsedTrigger
        rule.action = action
        rule.output = parsedOutput
        rule.path = PluginManagementSupport.string(request.itemValues["path"]) ?? ""
        rule.arguments = PluginManagementSupport.strings(request.itemValues["arguments"]) ?? []
        rule.enabled = PluginManagementSupport.bool(request.itemValues["enabled"]) ?? true
        if let index = settings.configuration.rules.firstIndex(where: { $0.id == rule.id }) {
            settings.configuration.rules[index] = rule
        } else {
            settings.configuration.rules.append(rule)
        }
        return descriptor().jsonValue
    }
}

#endif
