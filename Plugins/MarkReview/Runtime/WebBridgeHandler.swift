import AppKit
import Foundation
import PluginSDK
import UniformTypeIdentifiers
import WebKit

/// 前端 invoke 的原生实现（命令名与参数键与旧版 Rust 命令逐字对等）。
/// JS 侧契约见 Web/src/bridge.ts：{id, cmd, args} 进、__MR_resolve/__MR_reject 回。
final class WebBridgeHandler: NSObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
    /// 所属 WebView（创建后由工厂回填；弱引用，窗口销毁即失效）。
    weak var webView: WKWebView?

    /// 窗口管理器（弱引用；窗口销毁后管理器先行清理）。
    /// 仅在 @MainActor 方法内访问。
    weak var manager: ReviewWindowManager?

    /// 本窗口标签（main / review-N / inbox）。
    let label: String

    init(label: String, manager: ReviewWindowManager?) {
        self.label = label
        self.manager = manager
        super.init()
    }

    // MARK: - WKScriptMessageHandler

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        // 仅接受本窗口主 frame 的消息（防内嵌内容借桥越界，m11）。
        guard message.webView === webView, message.frameInfo.isMainFrame else { return }
        guard let body = message.body as? [String: Any],
            let id = intValue(body["id"]),
            let cmd = body["cmd"] as? String
        else { return }
        let args = jsonValue(from: body["args"]) ?? .object([:])
        Task { @MainActor [weak self] in
            await self?.handle(id: id, cmd: cmd, args: args)
        }
    }

    @MainActor
    private func handle(id: Int, cmd: String, args: JSONValue) async {
        do {
            let result = try await dispatch(cmd: cmd, args: args)
            notifyResolve(id: id, value: result)
        } catch {
            let messageText = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
            notifyReject(id: id, message: messageText)
        }
    }

    private func notifyResolve(id: Int, value: JSONValue) {
        let literal = StrictJSON.encodeString(value)
        webView?.evaluateJavaScript("window.__MR_resolve(\(id), \(literal))", completionHandler: nil)
    }

    private func notifyReject(id: Int, message: String) {
        let literal = StrictJSON.encodeString(.string(message))
        webView?.evaluateJavaScript("window.__MR_reject(\(id), \(literal))", completionHandler: nil)
    }

    // MARK: - 导航与窗口打开

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.cancel)
            return
        }
        switch url.scheme?.lowercased() {
        case "markreview":
            decisionHandler(.allow)
        case "http", "https":
            NSWorkspace.shared.open(url)
            decisionHandler(.cancel)
        default:
            decisionHandler(.cancel)
        }
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url,
            let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
            NSWorkspace.shared.open(url)
        }
        return nil
    }

    // MARK: - 命令分派

    @MainActor
    private func dispatch(cmd: String, args: JSONValue) async throws -> JSONValue {
        guard manager != nil else {
            throw MarkReviewBridgeFailure(message: "窗口管理器不可用")
        }
        if let result = try await handleDocumentCommand(cmd: cmd, args: args) { return result }
        if let result = try await handleWindowCommand(cmd: cmd, args: args) { return result }
        if let result = try await handleListCommand(cmd: cmd, args: args) { return result }
        throw MarkReviewBridgeFailure(message: "未知命令：\(cmd)")
    }

    /// 文档与文件类命令（返回 nil 表示未认领本命令）。
    @MainActor
    private func handleDocumentCommand(cmd: String, args: JSONValue) async throws -> JSONValue? {
        guard let manager else { throw MarkReviewBridgeFailure(message: "窗口管理器不可用") }
        switch cmd {
        case "get_document_for_window":
            let targetLabel = stringArg(args, "label") ?? label
            guard let document = manager.document(for: targetLabel) else { return .null }
            return try Self.jsonValue(document)
        case "submit_review":
            let requestId = stringArg(args, "requestId") ?? ""
            let status = stringArg(args, "status") ?? ""
            let content = stringArg(args, "content") ?? ""
            let comment = stringArg(args, "comment")
            let filePath = stringArg(args, "filePath")
            // 批准且有原文件时写回（与旧版一致：写失败忽略，不阻断裁决回传）。
            if status == "approved", let filePath {
                try? content.write(toFile: filePath, atomically: false, encoding: .utf8)
            }
            let result = MarkReviewResult(status: status, content: content, comment: comment, filePath: filePath)
            guard manager.resolve(requestId: requestId, result: result) else {
                throw MarkReviewBridgeFailure(message: "未找到该 request_id 对应的待审阅请求")
            }
            return .null
        case "open_file_from_path":
            let path = stringArg(args, "path") ?? ""
            let content: String
            do {
                content = try String(contentsOfFile: path, encoding: .utf8)
            } catch {
                throw MarkReviewBridgeFailure(message: "无法读取 \(path)：\(error.localizedDescription)")
            }
            let document = MarkReviewDocument(
                content: content,
                filePath: path,
                title: (path as NSString).lastPathComponent,
                requestId: nil
            )
            return try Self.jsonValue(document)
        case "save_file_to_path":
            let path = stringArg(args, "path") ?? ""
            let content = stringArg(args, "content") ?? ""
            do {
                try content.write(toFile: path, atomically: false, encoding: .utf8)
            } catch {
                throw MarkReviewBridgeFailure(message: "无法写入 \(path)：\(error.localizedDescription)")
            }
            return .null
        case "dialog_open":
            return .stringOrNull(promptOpenPanel(options: args))
        case "dialog_save":
            return .stringOrNull(promptSavePanel(options: args))
        case "console_error":
            // 前端控制台错误回传（门控环境变量，缺省静默）。
            if ProcessInfo.processInfo.environment["MARKREVIEW_DEBUG_CONSOLE"] == "1",
                let messageText = stringArg(args, "message") {
                FileHandle.standardError.write(Data("[web] \(messageText)\n".utf8))
            }
            return .null
        default:
            return nil
        }
    }

    /// 窗口类命令：全屏与钉位。
    @MainActor
    private func handleWindowCommand(cmd: String, args: JSONValue) async throws -> JSONValue? {
        guard let manager else { throw MarkReviewBridgeFailure(message: "窗口管理器不可用") }
        switch cmd {
        case "toggle_fullscreen":
            guard let panel = manager.panel(for: label) else {
                throw MarkReviewBridgeFailure(message: "窗口不存在")
            }
            let target = !panel.styleMask.contains(.fullScreen)
            panel.toggleFullScreen(nil)
            return .bool(target)
        case "is_fullscreen":
            guard let panel = manager.panel(for: label) else {
                throw MarkReviewBridgeFailure(message: "窗口不存在")
            }
            return .bool(panel.styleMask.contains(.fullScreen))
        case "get_pin_state":
            return try Self.jsonValue(manager.pinState(for: label))
        case "set_pin":
            let slot = stringArg(args, "slot")
            return try Self.jsonValue(manager.setPin(label: label, slot: slot))
        case "pin_next":
            return try Self.jsonValue(manager.pinNext(label: label))
        case "set_expanded":
            let expanded = boolArg(args, "expanded") ?? false
            return try Self.jsonValue(manager.setExpanded(label: label, expanded: expanded))
        case "get_slot_occupancy":
            return try Self.jsonValue(manager.slotOccupancy())
        default:
            return nil
        }
    }

    /// 列表与聚焦类命令。
    @MainActor
    private func handleListCommand(cmd: String, args: JSONValue) async throws -> JSONValue? {
        guard let manager else { throw MarkReviewBridgeFailure(message: "窗口管理器不可用") }
        switch cmd {
        case "get_review_list":
            return try Self.jsonValue(manager.reviewList())
        case "focus_review_window":
            if let target = stringArg(args, "label") {
                manager.focusWindow(label: target)
            }
            return .null
        case "open_review_inbox":
            manager.openInbox()
            return .null
        default:
            return nil
        }
    }

    // MARK: - 原生对话框

    private func promptOpenPanel(options: JSONValue) -> String? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = contentTypes(from: options)
        guard panel.runModal() == .OK else { return nil }
        return panel.url?.path
    }

    @MainActor
    private func promptSavePanel(options: JSONValue) -> String? {
        let panel = NSSavePanel()
        // invoke 的参数层为 {options: {...}}，与 contentTypes 同口径解包。
        let nested: JSONValue = {
            if case .object(let object) = options, let inner = object["options"] { return inner }
            return options
        }()
        if let defaultPath = stringArg(nested, "defaultPath"), !defaultPath.isEmpty {
            panel.nameFieldStringValue = (defaultPath as NSString).lastPathComponent
            let directory = (defaultPath as NSString).deletingLastPathComponent
            if !directory.isEmpty {
                panel.directoryURL = URL(fileURLWithPath: directory)
            }
        }
        panel.allowedContentTypes = contentTypes(from: options)
        guard panel.runModal() == .OK else { return nil }
        return panel.url?.path
    }

    private func contentTypes(from options: JSONValue) -> [UTType] {
        guard case .object(let object) = options,
            case .object(let nested) = object["options"] ?? .null,
            case .array(let filters) = nested["filters"],
            let first = filters.first,
            case .object(let filter) = first,
            case .array(let extensions) = filter["extensions"]
        else { return [.plainText] }
        let types = extensions.compactMap { element -> UTType? in
            guard case .string(let ext) = element else { return nil }
            return UTType(filenameExtension: ext)
        }
        return types.isEmpty ? [.plainText] : types
    }

    // MARK: - 工具

    private func stringArg(_ args: JSONValue, _ key: String) -> String? {
        guard case .object(let object) = args, case .string(let value) = object[key] else { return nil }
        return value
    }

    private func boolArg(_ args: JSONValue, _ key: String) -> Bool? {
        guard case .object(let object) = args, case .bool(let value) = object[key] else { return nil }
        return value
    }

    private func intValue(_ value: Any?) -> Int? {
        if let number = value as? NSNumber { return number.intValue }
        if let int = value as? Int { return int }
        return nil
    }

    /// Any（WKScriptMessage body，经 plist 往返）→ JSONValue。
    private func jsonValue(from value: Any?) -> JSONValue? {
        guard let value else { return .null }
        guard JSONSerialization.isValidJSONObject(value),
            let data = try? JSONSerialization.data(withJSONObject: value, options: [])
        else { return nil }
        return try? StrictJSON.parse(data)
    }

    /// Codable → JSONValue（键名走各类型 CodingKeys，与前端字段逐字对齐）。
    private static func jsonValue<T: Encodable>(_ value: T) throws -> JSONValue {
        let data = try JSONEncoder().encode(value)
        return try StrictJSON.parse(data)
    }
}

private extension JSONValue {
    static func stringOrNull(_ value: String?) -> JSONValue {
        value.map { JSONValue.string($0) } ?? .null
    }
}
