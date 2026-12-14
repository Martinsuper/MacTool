import Foundation
import PluginSDK
import WebKit

/// 前端资源目录解析：开发覆盖环境变量优先，其次包内 Resources/dist
/// （.app 内 folder reference 的落位即 Contents/Resources/dist）。
enum MarkReviewWebAssets {
    static var distDirectory: URL {
        if let override = ProcessInfo.processInfo.environment["MARKREVIEW_WEB_DIST"], !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        let resources = Bundle.main.resourceURL ?? Bundle.main.bundleURL
        return resources.appendingPathComponent("dist", isDirectory: true)
    }
}

/// 以自定义 scheme 供给包内前端资源（行为与旧版 Tauri 资源同等）：
/// WKWebView 下 file:// 加载 ES 模块会撞 CORS，scheme handler 可靠且
/// 相对路径（vite base './'）天然成立。只读 dist 目录，路径逃逸直接失败。
final class MarkReviewSchemeHandler: NSObject, WKURLSchemeHandler {
    private let root: URL
    /// 解引用符号链接后的根（越界判定以此为准，m10）。
    private let resolvedRoot: URL

    init(root: URL) {
        self.root = root.standardizedFileURL
        self.resolvedRoot = root.resolvingSymlinksInPath().standardizedFileURL
        super.init()
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else {
            urlSchemeTask.didFailWithError(MarkReviewBridgeFailure(message: "请求 URL 缺失"))
            return
        }
        var path = url.path
        if path.isEmpty || path == "/" { path = "/index.html" }
        let fileURL = root.appendingPathComponent(String(path.dropFirst())).standardizedFileURL
        let resolvedFile = fileURL.resolvingSymlinksInPath().standardizedFileURL
        guard resolvedFile.path.hasPrefix(resolvedRoot.path + "/") || resolvedFile.path == resolvedRoot.path else {
            urlSchemeTask.didFailWithError(MarkReviewBridgeFailure(message: "资源路径越界：\(path)"))
            return
        }
        do {
            let data = try Data(contentsOf: resolvedFile)
            guard let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Type": Self.mimeType(forExtension: fileURL.pathExtension),
                    "Content-Length": "\(data.count)"
                ]
            ) else {
                urlSchemeTask.didFailWithError(MarkReviewBridgeFailure(message: "响应构造失败"))
                return
            }
            urlSchemeTask.didReceive(response)
            urlSchemeTask.didReceive(data)
            urlSchemeTask.didFinish()
        } catch {
            urlSchemeTask.didFailWithError(error)
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}

    private static func mimeType(forExtension ext: String) -> String {
        switch ext.lowercased() {
        case "html", "htm": "text/html"
        case "js", "mjs": "text/javascript"
        case "css": "text/css"
        case "json": "application/json"
        case "png": "image/png"
        case "jpg", "jpeg": "image/jpeg"
        case "gif": "image/gif"
        case "svg": "image/svg+xml"
        case "ico": "image/x-icon"
        case "woff": "font/woff"
        case "woff2": "font/woff2"
        case "ttf": "font/ttf"
        case "txt": "text/plain"
        case "map": "application/json"
        default: "application/octet-stream"
        }
    }
}

/// WKWebView 装配：桥接 handler 注册、原生全局注入（文档开始时）、
/// scheme handler 与页面加载。每个窗口的 label 经注入脚本告知前端。
enum ReviewWebViewFactory {
    @MainActor
    static func makeWebView(label: String, bridge: WebBridgeHandler) -> WKWebView {
        let controller = WKUserContentController()
        controller.add(bridge, name: "bridge")
        let labelLiteral = StrictJSON.encodeString(.string(label))
        let script = WKUserScript(
            source: "window.__MR_NATIVE__=true;window.__MR_LABEL__=\(labelLiteral);",
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        )
        controller.addUserScript(script)

        let configuration = WKWebViewConfiguration()
        configuration.userContentController = controller
        configuration.setURLSchemeHandler(
            MarkReviewSchemeHandler(root: MarkReviewWebAssets.distDirectory),
            forURLScheme: "markreview"
        )
        // file 访问相关开关对 scheme 负载无害，保留以便个别资源回退路径可用。
        configuration.preferences.setValue(true, forKey: "allowFileAccessFromFileURLs")

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = bridge
        webView.uiDelegate = bridge
        bridge.webView = webView

        let page = label == "inbox" ? "inbox.html" : "index.html"
        if let url = URL(string: "markreview://localhost/\(page)") {
            webView.load(URLRequest(url: url))
        }
        return webView
    }
}
