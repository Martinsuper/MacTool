//
// PluginSchemeHandler.swift
// MacTool 插件平台 · PluginUI 模块 · ManagedWebView
//
// 托管 WebView 资源加载（第 5.2 节）：拦截
// `mactool-plugin://<pluginID>/<relativePath>`，按 pluginID 查
// webviewRoot 表后双重防穿越——先以 PackagePathConfinement 做语法
// 校验，再对候选路径与根路径各做 resolvingSymlinksInPath() 后仍须
// 位于 webviewRoot 内（符号链接逃逸返回 403）；MIME 按扩展名映射，
// 缺文件 404。纯解析逻辑抽在 PluginSchemePathResolver 供单测直测。
//

import Foundation
import PluginSDK
import WebKit

// MARK: - 解析结果

///  scheme 解析裁决（纯值，可单测断言）。
public enum PluginSchemeResolution: Sendable, Equatable {
    /// 命中文件：绝对 URL 与 MIME 类型。
    case found(fileURL: URL, mimeType: String)
    /// 根内路径合法但文件不存在（404）。
    case notFound
    /// 路径穿越/符号链接逃逸（403）。
    case forbidden
    /// pluginID 不在查表内（404）。
    case unknownPlugin
    /// scheme 或 URL 结构非法（400）。
    case invalidRequest
}

// MARK: - 纯解析器

/// `mactool-plugin://` 纯路径解析器（同步、无 WebKit 依赖）。
public enum PluginSchemePathResolver {
    /// 托管 scheme 名。
    public static let scheme = "mactool-plugin"

    /// 解析完整 URL（查表 pluginID → webviewRoot）。
    public static func resolve(
        url: URL,
        roots: [String: URL]
    ) -> PluginSchemeResolution {
        guard url.scheme == scheme else { return .invalidRequest }
        guard let pluginID = url.host, !pluginID.isEmpty else {
            return .invalidRequest
        }
        let relativePath = decodedRelativePath(from: url)
        return resolve(pluginID: pluginID, relativePath: relativePath, roots: roots)
    }

    /// 解析 pluginID + 相对路径（已脱离 URL 结构，供桥接层与测试）。
    public static func resolve(
        pluginID: String,
        relativePath: String,
        roots: [String: URL]
    ) -> PluginSchemeResolution {
        guard let root = rootURL(for: pluginID, in: roots) else {
            return .unknownPlugin
        }
        return resolve(relativePath: relativePath, root: root)
    }

    /// 查根表：pluginID 以小写归一（URL host 天然小写，清单 ID 本身小写）。
    public static func rootURL(for pluginID: String, in roots: [String: URL]) -> URL? {
        if let direct = roots[pluginID] { return direct }
        return roots[pluginID.lowercased()]
    }

    /// 根内解析（相对路径已校验）：空路径回退 index.html。
    public static func resolve(
        relativePath: String,
        root: URL
    ) -> PluginSchemeResolution {
        let relative = relativePath.isEmpty ? "index.html" : relativePath
        // 语法防穿越：与清单同一套 PackagePathConfinement 口径。
        guard PackagePathConfinement.violations(in: relative).isEmpty else {
            return .forbidden
        }
        let resolvedRoot = root.resolvingSymlinksInPath().standardizedFileURL
        let candidate = root
            .appendingPathComponent(relative, isDirectory: false)
            .standardizedFileURL
        // 词法包含校验（拦标准化后出根；根自身先标准化，符号链接根不误伤）。
        guard isWithin(candidate, root: root.standardizedFileURL) else {
            return .forbidden
        }
        // 符号链接包含校验（拦根内链接指向根外）。
        let resolvedCandidate = candidate.resolvingSymlinksInPath().standardizedFileURL
        guard isWithin(resolvedCandidate, root: resolvedRoot) else {
            return .forbidden
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolvedCandidate.path, isDirectory: &isDirectory),
            !isDirectory.boolValue else {
            return .notFound
        }
        return .found(
            fileURL: resolvedCandidate,
            mimeType: mimeType(forPathExtension: resolvedCandidate.pathExtension)
        )
    }

    /// 路径是否等于根或位于根之下（逐段前缀比较，避免 "/a-b" 冒充 "/a"）。
    static func isWithin(_ url: URL, root: URL) -> Bool {
        let candidatePath = url.path
        let rootPath = root.path
        if candidatePath == rootPath { return true }
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        return candidatePath.hasPrefix(prefix)
    }

    /// URL 路径提取：去首斜杠并 percent 解码（解码失败按原样走后续校验）。
    static func decodedRelativePath(from url: URL) -> String {
        let rawPath = url.path
        let withoutLeadingSlash = rawPath.hasPrefix("/")
            ? String(rawPath.dropFirst())
            : rawPath
        return withoutLeadingSlash.removingPercentEncoding ?? withoutLeadingSlash
    }

    /// 扩展名（小写）→ MIME 类型映射表。
    private static let mimeTypeTable: [String: String] = [
        "html": "text/html; charset=utf-8",
        "htm": "text/html; charset=utf-8",
        "js": "text/javascript; charset=utf-8",
        "mjs": "text/javascript; charset=utf-8",
        "css": "text/css; charset=utf-8",
        "json": "application/json",
        "svg": "image/svg+xml",
        "png": "image/png",
        "jpg": "image/jpeg",
        "jpeg": "image/jpeg",
        "gif": "image/gif",
        "webp": "image/webp",
        "ico": "image/x-icon",
        "woff": "font/woff",
        "woff2": "font/woff2",
        "ttf": "font/ttf",
        "otf": "font/otf",
        "txt": "text/plain; charset=utf-8",
        "md": "text/markdown; charset=utf-8",
        "markdown": "text/markdown; charset=utf-8",
        "wasm": "application/wasm",
        "pdf": "application/pdf",
        "mp3": "audio/mpeg",
        "mp4": "video/mp4",
        "xml": "application/xml"
    ]

    /// 扩展名 → MIME 类型（小写不敏感；未收录回 octet-stream）。
    public static func mimeType(forPathExtension ext: String) -> String {
        mimeTypeTable[ext.lowercased()] ?? "application/octet-stream"
    }
}

// MARK: - WKURLSchemeHandler

/// WebKit scheme 处理器：同步读小文件并回送响应（查表不可变，任意线程可调）。
public final class PluginSchemeHandler: NSObject, WKURLSchemeHandler {
    /// pluginID → webviewRoot 查表（构造后不可变）。
    public let roots: [String: URL]

    public init(roots: [String: URL]) {
        self.roots = roots
        super.init()
    }

    public func webView(
        _ webView: WKWebView,
        start urlSchemeTask: WKURLSchemeTask
    ) {
        guard let url = urlSchemeTask.request.url else {
            respondText(urlSchemeTask, statusCode: 400, body: "invalid request")
            return
        }
        switch PluginSchemePathResolver.resolve(url: url, roots: roots) {
        case .found(let fileURL, let mimeType):
            guard let data = try? Data(contentsOf: fileURL) else {
                respondText(urlSchemeTask, statusCode: 404, body: "not found")
                return
            }
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Type": mimeType,
                    "Content-Length": String(data.count),
                    "Access-Control-Allow-Origin": "*",
                    "Cache-Control": "no-store"
                ]
            )
            guard let httpResponse = response else {
                respondText(urlSchemeTask, statusCode: 500, body: "internal error")
                return
            }
            urlSchemeTask.didReceive(httpResponse)
            urlSchemeTask.didReceive(data)
            urlSchemeTask.didFinish()
        case .notFound:
            respondText(urlSchemeTask, statusCode: 404, body: "not found")
        case .unknownPlugin:
            respondText(urlSchemeTask, statusCode: 404, body: "unknown plugin")
        case .forbidden:
            respondText(urlSchemeTask, statusCode: 403, body: "forbidden")
        case .invalidRequest:
            respondText(urlSchemeTask, statusCode: 400, body: "invalid request")
        }
    }

    public func webView(
        _ webView: WKWebView,
        stop urlSchemeTask: WKURLSchemeTask
    ) {
        // 同步响应已完成；停止时无进行中工作。
    }

    private func respondText(
        _ urlSchemeTask: WKURLSchemeTask,
        statusCode: Int,
        body: String
    ) {
        guard let url = urlSchemeTask.request.url else { return }
        let data = Data(body.utf8)
        guard let response = HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "Content-Type": "text/plain; charset=utf-8",
                "Content-Length": String(data.count),
                "Access-Control-Allow-Origin": "*",
                "Cache-Control": "no-store"
            ]
        ) else { return }
        urlSchemeTask.didReceive(response)
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }
}
