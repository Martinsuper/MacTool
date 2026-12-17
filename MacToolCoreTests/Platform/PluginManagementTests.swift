//
// PluginManagementTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// 宿主管理协议（PluginSDK.PluginManagement）单元测试：
// - 六种 operation 的请求 JSON 往返（含 setHotkey 清除的 .null 与缺席区分）；
// - 非法 operation 解析拒绝；
// - 描述（状态/动作/热键/列表/字段/条目）JSON 往返等值；
// - 业务失败返回与成功返回的判别。
//

import CoreTypes
import Foundation
import PluginSDK
import XCTest

final class PluginManagementTests: XCTestCase {
    func testDescribeRequestRoundTrip() {
        let request = PluginManagementRequest.describe()
        XCTAssertEqual(PluginManagementRequest(json: request.jsonValue), request)
    }

    func testActionRequestRoundTrip() {
        let request = PluginManagementRequest.action("clearAll")
        XCTAssertEqual(PluginManagementRequest(json: request.jsonValue), request)
    }

    func testUpsertRequestRoundTrip() {
        let request = PluginManagementRequest.upsert(
            list: "phrases", itemID: "p1",
            values: ["trigger": .string("hi"), "values": .array([.string("你好")])]
        )
        XCTAssertEqual(PluginManagementRequest(json: request.jsonValue), request)
    }

    func testRemoveAndMoveRequestRoundTrip() {
        let remove = PluginManagementRequest.remove(list: "apps", itemID: "com.example")
        XCTAssertEqual(PluginManagementRequest(json: remove.jsonValue), remove)
        let move = PluginManagementRequest.move(list: "apps", itemID: "com.example", direction: -1)
        XCTAssertEqual(PluginManagementRequest(json: move.jsonValue), move)
    }

    func testSetHotkeyClearDistinguishesNullFromAbsent() {
        let clear = PluginManagementRequest.setHotkey(id: "popup", value: nil)
        let parsed = PluginManagementRequest(json: clear.jsonValue)
        XCTAssertEqual(parsed, clear)
        XCTAssertEqual(parsed?.hotkeyValue, .null)

        let absent = PluginManagementRequest(operation: .setHotkey, itemID: "popup")
        XCTAssertEqual(PluginManagementRequest(json: absent.jsonValue), absent)
        XCTAssertNil(PluginManagementRequest(json: absent.jsonValue)?.hotkeyValue)
    }

    func testInvalidOperationRejected() {
        XCTAssertNil(PluginManagementRequest(json: .object(["operation": .string("nope")])))
        XCTAssertNil(PluginManagementRequest(json: .object([:])))
    }

    func testDescriptorRoundTrip() {
        let descriptor = PluginManagementDescriptor(
            status: [.init(key: "count", label: "条数", value: "3")],
            actions: [.init(key: "clear", title: "清除", destructive: true, needsConfirmation: true)],
            hotkeys: [.init(key: "popup", title: "唤出键", kind: "hotkey", label: "⌘C",
                            value: .object(["key": .number(.int(8)), "modifiers": .number(.int(256))]))],
            lists: [PluginManagementList(
                key: "apps", title: "应用",
                fields: [
                    .init(key: "name", title: "名称", kind: .string, required: true),
                    .init(key: "mode", title: "模式", kind: .enumeration,
                          enumValues: [.string("hold")], enumTitles: ["hold": "按住"]),
                    .init(key: "hotkey", title: "快捷键", kind: .hotkey)
                ],
                items: [PluginManagementItem(id: "a", values: [
                    "name": .string("App"), "mode": .string("hold"), "hotkey": .null
                ])],
                canCreate: true, canUpdate: true, canDelete: true, canMove: true,
                deleteTitle: "移除", createTitle: "添加应用…",
                summaryKeys: ["name"], emptyText: "暂无"
            )]
        )
        XCTAssertEqual(PluginManagementDescriptor(json: descriptor.jsonValue), descriptor)
    }

    func testSecretFieldRoundTripAndLegacyDecode() {
        let field = PluginManagementField(
            key: "apiKey", title: "API Key", kind: .string,
            isSecret: true, placeholder: "留空保持不变"
        )
        XCTAssertEqual(PluginManagementField(json: field.jsonValue), field)
        // 旧形态（无 secret/placeholder）仍解析为普通字段。
        let legacy = PluginManagementField(json: .object([
            "key": .string("name"), "title": .string("名称"), "kind": .string("string")
        ]))
        XCTAssertEqual(legacy?.isSecret, false)
        XCTAssertNil(legacy?.placeholder)
    }

    func testVisibleWhenAndURLKeyRoundTripAndEvaluation() {
        let list = PluginManagementList(
            key: "rules", title: "规则",
            fields: [
                .init(key: "action", title: "动作", kind: .enumeration, required: true,
                      enumValues: [.string("shortcut"), .string("open"), .string("copy")]),
                .init(key: "output", title: "输出", kind: .inputChord,
                      visibleWhen: .init(field: "action", equals: .string("shortcut"))),
                .init(key: "path", title: "路径", kind: .string,
                      visibleWhen: .init(field: "action", equalsValues: [.string("open"), .string("script")]))
            ],
            items: [PluginManagementItem(id: "1", values: ["action": .string("open"), "path": .string("/tmp/x")])],
            summaryKeys: ["action"], urlKey: "path", confirmMessage: "确认保存？"
        )
        XCTAssertEqual(PluginManagementList(json: list.jsonValue), list)
        // 单值走 equals、多值走 oneOf 的 JSON 形态。
        guard case .object(let shortcutObject)? = list.fields[1].visibleWhen?.jsonValue,
              case .object(let pathObject)? = list.fields[2].visibleWhen?.jsonValue else {
            return XCTFail("visibleWhen JSON 形态缺失")
        }
        XCTAssertEqual(shortcutObject["equals"], .string("shortcut"))
        XCTAssertNil(pathObject["equals"])
        XCTAssertEqual(pathObject["oneOf"], .array([.string("open"), .string("script")]))

        let outputCondition = list.fields[1].visibleWhen
        XCTAssertTrue(outputCondition?.isSatisfied(by: ["action": .string("shortcut")]) ?? false)
        XCTAssertFalse(outputCondition?.isSatisfied(by: ["action": .string("open")]) ?? true)
        XCTAssertFalse(outputCondition?.isSatisfied(by: [:]) ?? true)
        let pathCondition = list.fields[2].visibleWhen
        XCTAssertTrue(pathCondition?.isSatisfied(by: ["action": .string("script")]) ?? false)

        // 畸形条件解码为无条件（宽容旧插件），不使整字段丢失。
        let malformed = PluginManagementField(json: .object([
            "key": .string("output"), "title": .string("输出"), "kind": .string("inputChord"),
            "visibleWhen": .object(["field": .string("action")])
        ]))
        XCTAssertNil(malformed?.visibleWhen)
        XCTAssertEqual(malformed?.key, "output")
    }

    func testStatusItemFractionRoundTripAndClamping() {
        let withFraction = PluginManagementStatusItem(key: "quota", label: "AI 额度", value: "剩余 42%", fraction: 0.42)
        XCTAssertEqual(PluginManagementStatusItem(json: withFraction.jsonValue), withFraction)
        // 越界比例构造时钳制到 0...1；非有限值视为缺席。
        XCTAssertEqual(PluginManagementStatusItem(key: "k", label: "l", value: "v", fraction: 1.5).fraction, 1)
        XCTAssertEqual(PluginManagementStatusItem(key: "k", label: "l", value: "v", fraction: -0.5).fraction, 0)
        XCTAssertNil(PluginManagementStatusItem(key: "k", label: "l", value: "v", fraction: .nan).fraction)
        // 无 fraction 的旧形态 JSON 仍可解析且 fraction 为 nil（向后兼容）。
        let legacy = PluginManagementStatusItem(json: .object([
            "key": .string("quota"), "label": .string("AI 额度"), "value": .string("剩余 42%")
        ]))
        XCTAssertEqual(legacy?.fraction, nil)
        XCTAssertEqual(legacy?.value, "剩余 42%")
    }

    func testStatusItemFractionsRoundTripAndSentinel() {
        // 多层圆环层值：负数哨兵表示该层不存在，往返保持；越界正值钳制、非有限归哨兵。
        let layered = PluginManagementStatusItem(
            key: "quotaGPT", label: "GPT 额度", value: "剩余 42%",
            fraction: 0.42, fractions: [0.8, 0.42, -1], fractionLabels: ["5 小时", "7 天", "30 天"],
            fractionResetTexts: ["2h15m 后重置", "", "12/28 22:42（16 天后重置）"],
            iconLabel: "GPT"
        )
        XCTAssertEqual(PluginManagementStatusItem(json: layered.jsonValue), layered)
        let clamped = PluginManagementStatusItem(
            key: "k", label: "l", value: "v", fractions: [1.5, .nan, -3]
        )
        XCTAssertEqual(clamped.fractions, [1, -1, -1])
        // 旧形态（无 fractions）解析仍为 nil。
        let legacy = PluginManagementStatusItem(json: .object([
            "key": .string("quota"), "label": .string("AI 额度"), "value": .string("剩余 42%"),
            "fraction": .number(try! JSONNumber(0.42))
        ]))
        XCTAssertEqual(legacy?.fractions, nil)
        XCTAssertEqual(legacy?.fraction, 0.42)
    }

    func testOptionalAvailabilityAndSettingsHintsRoundTrip() {
        // 动作可用性/禁用原因/确认文案往返保持；旧形态 JSON 解析为 nil（兼容）。
        let action = PluginManagementAction(
            key: "lock", title: "锁定保险库", needsConfirmation: true,
            isEnabled: false, disabledReason: "保险库未打开",
            confirmationMessage: "锁定后需重新解锁，确定吗？"
        )
        XCTAssertEqual(PluginManagementAction(json: action.jsonValue), action)
        let legacyAction = PluginManagementAction(json: .object([
            "id": .string("lock"), "title": .string("锁定保险库")
        ]))
        XCTAssertNil(legacyAction?.isEnabled)
        XCTAssertNil(legacyAction?.disabledReason)
        XCTAssertNil(legacyAction?.confirmationMessage)
        // 状态行去配置标记往返保持；缺省不写出（旧形态字节不变）。
        let hinted = PluginManagementStatusItem(key: "ocr", label: "识别服务", value: "本地", opensSettings: true)
        XCTAssertEqual(PluginManagementStatusItem(json: hinted.jsonValue), hinted)
        let plain = PluginManagementStatusItem(key: "k", label: "l", value: "v")
        XCTAssertNil(plain.jsonValue["opensSettings"])
        XCTAssertEqual(PluginManagementStatusItem(json: plain.jsonValue), plain)
    }

    func testFailureMessageDiscrimination() {
        let failure = PluginManagementDescriptor.failure("条目不存在")
        XCTAssertEqual(PluginManagementDescriptor.failureMessage(in: failure), "条目不存在")
        let success = PluginManagementDescriptor().jsonValue(message: "已打开窗口")
        XCTAssertNil(PluginManagementDescriptor.failureMessage(in: success))
        if case .string(let message)? = success["message"] {
            XCTAssertEqual(message, "已打开窗口")
        } else {
            XCTFail("成功返回缺少 message")
        }
    }
}
