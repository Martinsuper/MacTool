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
                    .init(key: "hotkey", title: "快捷键", kind: .hotkey),
                ],
                items: [PluginManagementItem(id: "a", values: [
                    "name": .string("App"), "mode": .string("hold"), "hotkey": .null,
                ])],
                canCreate: true, canUpdate: true, canDelete: true, canMove: true,
                deleteTitle: "移除", createTitle: "添加应用…",
                summaryKeys: ["name"], emptyText: "暂无"
            )]
        )
        XCTAssertEqual(PluginManagementDescriptor(json: descriptor.jsonValue), descriptor)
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
