//
// ManagedWebViewBridge.swift
// MacTool 插件平台 · PluginUI 模块 · ManagedWebView
//
// 页面 ↔ 宿主桥（第 5.2 节）：DocumentStart 注入 `window.mactool`：
// - `invoke(command, args?)` / `dialog.open|save(opts)` 返回 Promise，
//   经同一 invoke 通道以随机 id 关联，宿主以 mactool:invokeResult
//   CustomEvent 回送结果；
// - `on(event, handler)` 监听宿主推送的 mactool:event 事件，返回退订；
// - `window.pin|unpin|expand|close` 经 mactoolBridge 消息通道回宿主。
// 解码层（decode）为纯函数：WKScriptMessage.body（字典）→ 强类型消息。
//

import Foundation
import WebKit

// MARK: - 消息

/// 页面对话框种类。
public enum ManagedWebViewDialogKind: String, Sendable, Hashable, CaseIterable {
    /// 打开文件对话框。
    case open
    /// 保存文件对话框。
    case save
}

/// 桥消息（页面 → 宿主）：与 JS 侧 postMessage 载荷一一对应。
public enum ManagedWebViewBridgeMessage: Sendable, Equatable {
    /// 命令调用：id 关联 Promise，argsJSON 为参数的 JSON 串（无参为 nil）。
    case invoke(id: String?, commandID: String, argsJSON: String?)
    /// 钉位（slot 为 nil 时用缺省槽位 top-right；无法识别的 slot 字符串亦然）。
    case pin(slot: WindowPinSlot?)
    /// 取消钉位。
    case unpin
    /// 展开/收起（expanded 为 nil 时切换）。
    case expand(expanded: Bool?)
    /// 关闭窗口。
    case close
    /// 打开文件对话框（optionsJSON 为选项的 JSON 串）。
    case dialogOpen(id: String?, optionsJSON: String?)
    /// 保存文件对话框（optionsJSON 为选项的 JSON 串）。
    case dialogSave(id: String?, optionsJSON: String?)

    /// 消息解码：body 为字典时按 type 裁决，畸形返回 nil（静默丢弃）。
    public static func decode(body: Any) -> ManagedWebViewBridgeMessage? {
        guard let object = body as? [String: Any],
            let type = object["type"] as? String else {
            return nil
        }
        switch type {
        case "invoke":
            guard let command = messageString(object, keys: ["command", "commandID", "commandId"]) else {
                return nil
            }
            return .invoke(
                id: object["id"] as? String,
                commandID: command,
                argsJSON: jsonString(object["args"])
            )
        case "pin":
            let slotRaw = object["slot"] as? String
            return .pin(slot: slotRaw.flatMap(WindowPinSlot.init(rawValue:)))
        case "unpin":
            return .unpin
        case "expand":
            return .expand(expanded: object["expanded"] as? Bool)
        case "close":
            return .close
        case "dialog":
            return decodeDialog(object)
        default:
            return nil
        }
    }

    /// dialog 子解码：action 为 open/save（缺省 open），id 关联 Promise。
    private static func decodeDialog(
        _ object: [String: Any]
    ) -> ManagedWebViewBridgeMessage? {
        let kind = ManagedWebViewDialogKind(
            rawValue: (object["action"] as? String) ?? "open"
        ) ?? .open
        let optionsJSON = jsonString(object["options"] ?? object["args"])
        let id = object["id"] as? String
        switch kind {
        case .open:
            return .dialogOpen(id: id, optionsJSON: optionsJSON)
        case .save:
            return .dialogSave(id: id, optionsJSON: optionsJSON)
        }
    }

    /// 按候选键顺序取首个非空字符串。
    private static func messageString(
        _ object: [String: Any], keys: [String]
    ) -> String? {
        for key in keys {
            if let value = object[key] as? String, !value.isEmpty {
                return value
            }
        }
        return nil
    }

    /// Any 值转 JSON 串（不可序列化返回 nil）。
    static func jsonString(_ value: Any?) -> String? {
        guard let value, JSONSerialization.isValidJSONObject(value) else {
            return nil
        }
        guard let data = try? JSONSerialization.data(
            withJSONObject: value, options: [.sortedKeys]
        ) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }
}

// MARK: - 桥接对象

/// WKScriptMessageHandler 桥：解码后经注入回调（MainActor）裁决。
/// 本类不可变持有 handler，didReceive 在调用线程解码后跳回 MainActor。
public final class ManagedWebViewBridge: NSObject, WKScriptMessageHandler {
    /// 脚本消息处理器名（JS 侧 `webkit.messageHandlers.mactoolBridge`）。
    public static let handlerName = "mactoolBridge"

    /// 公开错误信封键：结果 JSON 若含此键的非空字符串，页面 Promise 以其 reject。
    public static let bridgeErrorKey = "__mactoolBridgeError"

    /// 解码后消息回调（宿主窗口控制器实现执行面）。
    public let onMessage: (@MainActor (ManagedWebViewBridgeMessage) -> Void)?

    public init(
        onMessage: (@MainActor (ManagedWebViewBridgeMessage) -> Void)? = nil
    ) {
        self.onMessage = onMessage
        super.init()
    }

    public func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard let decoded = ManagedWebViewBridgeMessage.decode(body: message.body),
            let onMessage else {
            return
        }
        Task { @MainActor in
            onMessage(decoded)
        }
    }

    // MARK: 注入脚本

    /// DocumentStart 注入脚本源码（定义 window.mactool 与事件总线）。
    public static func scriptSource() -> String {
        """
        (function () {
          if (window.mactool) { return; }
          var handler = window.webkit && window.webkit.messageHandlers &&
            window.webkit.messageHandlers.mactoolBridge;
          function post(message) {
            if (handler) { handler.postMessage(message); }
          }
          function nextId(prefix) {
            return prefix + "-" + Math.random().toString(36).slice(2) + "-" + Date.now();
          }
          var pending = {};
          var listeners = {};
          function request(type, fields) {
            return new Promise(function (resolve, reject) {
              var id = nextId("mactool");
              pending[id] = { resolve: resolve, reject: reject };
              var message = Object.assign({ type: type, id: id }, fields || {});
              post(message);
            });
          }
          window.addEventListener("mactool:invokeResult", function (event) {
            var detail = (event && event.detail) || {};
            var entry = detail.id ? pending[detail.id] : null;
            if (entry) {
              delete pending[detail.id];
              if (typeof detail.error === "string" && detail.error.length > 0) {
                entry.reject(new Error(detail.error));
              } else if (detail.result && typeof detail.result === "object" && typeof detail.result.__mactoolBridgeError === "string" && detail.result.__mactoolBridgeError.length > 0) {
                entry.reject(new Error(detail.result.__mactoolBridgeError));
              } else {
                entry.resolve(detail.result === undefined ? null : detail.result);
              }
            }
          });
          window.addEventListener("mactool:event", function (event) {
            var detail = (event && event.detail) || {};
            var list = listeners[detail.event] || [];
            list.slice().forEach(function (entry) {
              try { entry.handler(detail.payload); } catch (e) {}
            });
          });
          window.mactool = {
            invoke: function (command, args) {
              return request("invoke", { command: String(command), args: args });
            },
            on: function (event, handlerFn) {
              var entry = { handler: handlerFn };
              (listeners[event] = listeners[event] || []).push(entry);
              return function unsubscribe() {
                var list = listeners[event] || [];
                var index = list.indexOf(entry);
                if (index >= 0) { list.splice(index, 1); }
              };
            },
            pin: function (slot) { post({ type: "pin", slot: slot || null }); },
            unpin: function () { post({ type: "unpin" }); },
            expand: function (expanded) {
              post({ type: "expand", expanded: typeof expanded === "boolean" ? expanded : null });
            },
            close: function () { post({ type: "close" }); },
            dialog: {
              open: function (opts) { return request("dialog", { action: "open", options: opts }); },
              save: function (opts) { return request("dialog", { action: "save", options: opts }); }
            }
          };
        })();
        """
    }

    /// DocumentStart 用户脚本（全部 frame 注入）。
    public static func userScript() -> WKUserScript {
        WKUserScript(
            source: scriptSource(),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
    }

    // MARK: 宿主 → 页面脚本

    /// 推送事件脚本：以 mactool:event CustomEvent 派发（payloadJSON 为 JSON 串）。
    public static func pushEventScript(event: String, payloadJSON: String) -> String {
        let eventLiteral = jsStringLiteral(event)
        let payloadLiteral = payloadJSON.isEmpty ? "null" : payloadJSON
        return "window.dispatchEvent(new CustomEvent(\"mactool:event\", "
            + "{ detail: { event: \(eventLiteral), payload: \(payloadLiteral) } }));"
    }

    /// 编码错误信封：`{"__mactoolBridgeError":"<message>"}`（失败回退 `"{}"`）。
    public static func encodedBridgeError(message: String) -> String {
        guard let data = try? JSONSerialization.data(
            withJSONObject: [bridgeErrorKey: message]
        ),
            let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }

    /// 从结果 JSON 提取错误信封消息（非信封/空消息返回 nil）。
    public static func extractBridgeError(from resultJSON: String) -> String? {
        guard !resultJSON.isEmpty,
            let data = resultJSON.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data),
            let dictionary = object as? [String: Any],
            let message = dictionary[bridgeErrorKey] as? String,
            !message.isEmpty else {
            return nil
        }
        return message
    }

    /// invoke 错误脚本：以 mactool:invokeResult 派发 error，页面 Promise 据此 reject。
    public static func invokeErrorScript(id: String, errorMessage: String) -> String {
        let idLiteral = jsStringLiteral(id)
        let errorLiteral = jsStringLiteral(errorMessage)
        return "window.dispatchEvent(new CustomEvent(\"mactool:invokeResult\", "
            + "{ detail: { id: \(idLiteral), error: \(errorLiteral) } }));"
    }

    /// invoke 结果脚本：以 mactool:invokeResult 派发，id 关联待决 Promise。
    public static func invokeResultScript(id: String, resultJSON: String) -> String {
        let idLiteral = jsStringLiteral(id)
        let resultLiteral = resultJSON.isEmpty ? "null" : resultJSON
        return "window.dispatchEvent(new CustomEvent(\"mactool:invokeResult\", "
            + "{ detail: { id: \(idLiteral), result: \(resultLiteral) } }));"
    }

    /// 字符串转 JS 字面量（JSON 编码后嵌入；失败回退空串字面量）。
    static func jsStringLiteral(_ value: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [value]),
            let text = String(data: data, encoding: .utf8),
            text.count >= 2 else {
            return "\"\""
        }
        return String(text.dropFirst().dropLast())
    }
}
