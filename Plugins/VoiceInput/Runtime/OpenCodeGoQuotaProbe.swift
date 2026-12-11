import Foundation

protocol OpenCodeGoQuotaProbing: Sendable {
    func fetch(cookie: String, workspaceId: String, now: Date) async -> ProviderQuotaSnapshot
}

struct OpenCodeGoCredentials: Equatable, Sendable {
    let cookie: String
    let workspaceId: String?
}

/// OpenCode Go 套餐额度探测：
/// 首选本机 opencode 服务（`opencode api GET /api/experimental/usage/limits`）：已登录的
/// opencode 客户端直接给出 Go 三窗口额度，无需浏览器 Cookie。服务不可用/未登录时回退到
/// 用户在设置页粘贴的 opencode.ai 浏览器 Cookie（或 Chrome DevTools "Copy as cURL"），
/// 经控制台 JSON API（`/console/api/orgs` → `/console/api/go/status`）查询，
/// 并兼容旧版 `/workspace/<id>/go` SSR 页面回退。
final class OpenCodeGoQuotaProbe: OpenCodeGoQuotaProbing, @unchecked Sendable {
    private let runner: QuotaProcessRunning
    private let http: QuotaHTTPFetching
    private let baseURL: URL
    private let binarySearchPaths: [String]

    init(runner: QuotaProcessRunning = SystemProcessRunner(),
         http: QuotaHTTPFetching = SystemHTTPFetcher(),
         baseURL: URL = URL(string: "https://opencode.ai")!,
         binarySearchPaths: [String]? = nil) {
        self.runner = runner
        self.http = http
        self.baseURL = baseURL
        if let binarySearchPaths {
            self.binarySearchPaths = binarySearchPaths
        } else {
            // 只用固定已知安装路径，不纳入 PATH（理由同 CodexQuotaProbe）。
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            self.binarySearchPaths = [
                "/opt/homebrew/bin/opencode",
                "/usr/local/bin/opencode",
                "\(home)/.npm-global/bin/opencode",
                "\(home)/.local/bin/opencode",
                "\(home)/.bun/bin/opencode"
            ]
        }
    }

    func fetch(cookie: String, workspaceId: String, now: Date = Date()) async -> ProviderQuotaSnapshot {
        // 1) 本机 opencode 服务优先：已登录的客户端直接返回 Go 额度，不需要 Cookie。
        if let agentSnap = await fetchViaLocalAgent(now: now) {
            return agentSnap
        }
        // 2) 回退 Cookie 路径（未在本机登录 opencode 客户端时使用）。
        let creds = Self.parseCredentials(cookieInput: cookie, workspaceIdInput: workspaceId)
        guard !creds.cookie.isEmpty else {
            return .unavailable(.opencodeGo, reason: "未配置 Cookie")
        }

        var resolvedWorkspaceID = creds.workspaceId
        if resolvedWorkspaceID == nil {
            switch await discoverWorkspaceID(cookie: creds.cookie) {
            case .success(let wsID):
                resolvedWorkspaceID = wsID
            case .failure(let reason):
                return .unavailable(.opencodeGo, reason: reason)
            }
        }

        guard let wsID = resolvedWorkspaceID, !wsID.isEmpty else {
            return .unavailable(.opencodeGo, reason: "未找到 Workspace")
        }

        if let snap = await fetchViaConsoleAPI(cookie: creds.cookie, workspaceID: wsID, now: now) { return snap }

        // 2) 回退旧版 SSR 路由：GET /workspace/<id>/go
        guard let goURL = URL(string: "/workspace/\(wsID)/go", relativeTo: baseURL)?.absoluteURL else {
            return .unavailable(.opencodeGo, reason: "Workspace ID 格式无效")
        }

        let headers = Self.browserHeaders(cookie: creds.cookie)
        do {
            let resp = try await http.request(
                url: goURL,
                method: "GET",
                headers: headers,
                body: nil,
                timeout: 10.0,
                allowLoopbackSelfSigned: false
            )
            if resp.statusCode == 401 || resp.statusCode == 403 {
                return .unavailable(.opencodeGo, reason: "Cookie 已失效，请重新粘贴")
            }
            guard (200...299).contains(resp.statusCode) else {
                return .unavailable(.opencodeGo, reason: "控制台请求失败 (HTTP \(resp.statusCode))")
            }
            if Self.looksLikeLoginPage(resp.body) {
                return .unavailable(.opencodeGo, reason: "登录态已过期，请重新粘贴 Cookie")
            }
            if let snap = Self.parseGoResponse(resp.body, now: now) {
                return snap
            }
            return .unavailable(.opencodeGo, reason: "未能解析 Go 套餐额度（请确认已开通 OpenCode Go）")
        } catch QuotaProbeError.timeout {
            return .unavailable(.opencodeGo, reason: "请求 opencode.ai 超时")
        } catch {
            return .unavailable(.opencodeGo, reason: "网络请求失败")
        }
    }

    /// 新版控制台 JSON API 路径：返回快照（含不可用原因）或 nil 表示回退 SSR 路径。
    private func fetchViaConsoleAPI(cookie: String, workspaceID: String, now: Date) async -> ProviderQuotaSnapshot? {
        // 1) 优先请求新版控制台 JSON API：GET /console/api/go/status（携带 x-org-id）
        guard let statusURL = URL(string: "/console/api/go/status", relativeTo: baseURL)?.absoluteURL else { return nil }
            var apiHeaders = Self.browserHeaders(cookie: cookie)
            apiHeaders["Accept"] = "application/json"
            apiHeaders["x-org-id"] = workspaceID
            do {
                let resp = try await http.request(
                    url: statusURL,
                    method: "GET",
                    headers: apiHeaders,
                    body: nil,
                    timeout: 10.0,
                    allowLoopbackSelfSigned: false
                )
                if resp.statusCode == 401 || resp.statusCode == 403 {
                    return .unavailable(.opencodeGo, reason: "Cookie 已失效，请重新粘贴")
                }
                if (200...299).contains(resp.statusCode) {
                    if let snap = Self.parseGoResponse(resp.body, now: now) {
                        return snap
                    }
                    if (try? JSONSerialization.jsonObject(with: resp.body)) is [String: Any] {
                        return .unavailable(.opencodeGo, reason: "未能解析 Go 套餐额度（请确认已开通 OpenCode Go）")
                    }
                } else if resp.statusCode != 404 {
                    return .unavailable(.opencodeGo, reason: "控制台请求失败 (HTTP \(resp.statusCode))")
                }
            } catch QuotaProbeError.timeout {
                return .unavailable(.opencodeGo, reason: "请求 opencode.ai 超时")
            } catch {
                return .unavailable(.opencodeGo, reason: "网络请求失败")
            }
        return nil
    }

    // MARK: - 本机 opencode 服务（首选路径）

    private func resolveOpencodeBinary() -> String? {
        let fm = FileManager.default
        var seen = Set<String>()
        for path in binarySearchPaths where seen.insert(path).inserted {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue, fm.isExecutableFile(atPath: path) {
                return path
            }
        }
        return nil
    }

    /// 经 `opencode api` 调本机后台服务的额度接口（CLI 负责服务发现与本地鉴权）；
    /// 二进制缺失、服务未运行、退出非零或响应不可解析时返回 nil，由 Cookie 路径兜底。
    private func fetchViaLocalAgent(now: Date) async -> ProviderQuotaSnapshot? {
        guard let binary = resolveOpencodeBinary() else { return nil }
        guard let output = try? await runner.run(
            executable: binary,
            arguments: ["api", "GET", "/api/experimental/usage/limits"],
            stdinData: nil,
            timeout: 8.0
        ), output.exitCode == 0 else { return nil }
        return Self.parseAgentLimitsResponse(output.stdout, now: now)
    }

    /// 解析本机服务 `GET /api/experimental/usage/limits` 响应：
    /// `data.go.{rolling,weekly,monthly}` 的 `percent` 为已用百分比、`resetsAt` 为毫秒时间戳。
    static func parseAgentLimitsResponse(_ data: Data, now: Date = Date()) -> ProviderQuotaSnapshot? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let container = (root["data"] as? [String: Any]) ?? root
        guard let go = container["go"] as? [String: Any] else { return nil }
        let w5 = parseAgentWindow(go["rolling"] as? [String: Any], defaultSeconds: 18_000)
        let w7 = parseAgentWindow(go["weekly"] as? [String: Any], defaultSeconds: 604_800)
        let w30 = parseAgentWindow(go["monthly"] as? [String: Any], defaultSeconds: 2_592_000)
        guard w5 != nil || w7 != nil || w30 != nil else { return nil }
        return makeSnapshot(fiveHour: w5, sevenDay: w7, thirtyDay: w30, planName: "Go", source: "opencode-agent", now: now)
    }

    private static func parseAgentWindow(_ dict: [String: Any]?, defaultSeconds: Int) -> QuotaWindow? {
        guard let dict else { return nil }
        guard let used = extractPercent(dict["percent"] ?? dict["usagePercent"] ?? dict["usedPercent"] ?? dict["used_percent"]) else { return nil }
        var resetAt: Date?
        if let ms = extractDouble(dict["resetsAt"] ?? dict["resetAt"] ?? dict["reset_at"]) {
            resetAt = Date(timeIntervalSince1970: ms > 10_000_000_000 ? ms / 1000.0 : ms)
        } else if let iso = (dict["resetsAt"] ?? dict["resetAt"] ?? dict["reset_at"]) as? String {
            resetAt = parseISO8601(iso)
        }
        return QuotaWindow(windowSeconds: defaultSeconds, usedPercent: used, resetAt: resetAt)
    }

    private enum DiscoveryResult {
        case success(String)
        case failure(String)
    }

    private func discoverWorkspaceID(cookie: String) async -> DiscoveryResult {
        // 1) 新版控制台接口：GET /console/api/orgs
        if let orgsURL = URL(string: "/console/api/orgs", relativeTo: baseURL)?.absoluteURL {
            var apiHeaders = Self.browserHeaders(cookie: cookie)
            apiHeaders["Accept"] = "application/json"
            do {
                let resp = try await http.request(
                    url: orgsURL,
                    method: "GET",
                    headers: apiHeaders,
                    body: nil,
                    timeout: 8.0,
                    allowLoopbackSelfSigned: false
                )
                if resp.statusCode == 401 || resp.statusCode == 403 {
                    return .failure("Cookie 已失效，请重新粘贴")
                }
                if (200...299).contains(resp.statusCode),
                   let orgID = Self.extractOrgIDFromOrgsJSON(resp.body) {
                    return .success(orgID)
                }
            } catch QuotaProbeError.timeout {
                return .failure("请求 opencode.ai 超时")
            } catch {
                // 继续回退旧版 HTML 发现路径
            }
        }

        // 2) 回退旧版控制台入口页扫描 wrk_/org_ ID
        let headers = Self.browserHeaders(cookie: cookie)
        for path in ["/", "/zen"] {
            guard let url = URL(string: path, relativeTo: baseURL)?.absoluteURL else { continue }
            do {
                let resp = try await http.request(
                    url: url,
                    method: "GET",
                    headers: headers,
                    body: nil,
                    timeout: 8.0,
                    allowLoopbackSelfSigned: false
                )
                if resp.statusCode == 401 || resp.statusCode == 403 {
                    return .failure("Cookie 已失效，请重新粘贴")
                }
                if (200...399).contains(resp.statusCode),
                   let text = String(data: resp.body, encoding: .utf8),
                   let wsID = Self.extractWorkspaceID(from: text) {
                    return .success(wsID)
                }
            } catch {
                continue
            }
        }
        return .failure("未自动识别 Workspace，请在设置页填写")
    }

    static func extractOrgIDFromOrgsJSON(_ data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) else { return nil }
        let items: [[String: Any]]
        if let arr = obj as? [[String: Any]] {
            items = arr
        } else if let dict = obj as? [String: Any],
                  let arr = (dict["orgs"] as? [[String: Any]]) ?? (dict["data"] as? [[String: Any]]) {
            items = arr
        } else {
            return nil
        }

        var fallbackID: String?
        for item in items {
            guard let rawID = item["id"] as? String else { continue }
            let id = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty else { continue }
            if fallbackID == nil { fallbackID = id }
            let blocked = (item["blocked"] as? Bool) ?? false
            if !blocked {
                return id
            }
        }
        return fallbackID
    }

    private static func browserHeaders(cookie: String) -> [String: String] {
        [
            "Cookie": cookie,
            "Accept": "text/html,application/xhtml+xml,application/json;q=0.9,*/*;q=0.8",
            "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
        ]
    }

    // MARK: - 凭证解析（支持纯 Cookie / Cookie: 前缀 / Chrome DevTools "Copy as cURL"）

    static func parseCredentials(cookieInput: String, workspaceIdInput: String) -> OpenCodeGoCredentials {
        let rawCookie = cookieInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let explicitWS = normalizeWorkspaceID(workspaceIdInput)
        guard !rawCookie.isEmpty else {
            return OpenCodeGoCredentials(cookie: "", workspaceId: explicitWS)
        }

        var extractedCookie = rawCookie
        var extractedWS: String? = explicitWS

        // 1) 支持直接粘贴 "Copy as cURL" 命令
        if rawCookie.lowercased().hasPrefix("curl ") || rawCookie.contains(" -H ") || rawCookie.contains(" -b ") {
            if extractedWS == nil {
                extractedWS = extractWorkspaceID(from: rawCookie)
            }
            if let curlCookie = extractCookieFromCurl(rawCookie) {
                extractedCookie = curlCookie
            }
        }

        // 2) 去掉可能包含的 "Cookie:" 前缀与换行
        if extractedCookie.lowercased().hasPrefix("cookie:") {
            extractedCookie = String(extractedCookie.dropFirst("cookie:".count))
        }
        extractedCookie = extractedCookie
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // 去掉误粘贴的首尾引号
        if (extractedCookie.hasPrefix("'") && extractedCookie.hasSuffix("'"))
            || (extractedCookie.hasPrefix("\"") && extractedCookie.hasSuffix("\"")),
           extractedCookie.count >= 2 {
            extractedCookie = String(extractedCookie.dropFirst().dropLast())
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        return OpenCodeGoCredentials(cookie: extractedCookie, workspaceId: extractedWS)
    }

    static func normalizeWorkspaceID(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let extracted = extractWorkspaceID(from: trimmed) {
            return extracted
        }
        // 允许非 wrk_ 前缀的自定义 ID，但仅限安全路径字符
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        guard trimmed.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        return trimmed
    }

    static func extractWorkspaceID(from text: String) -> String? {
        let patterns = [
            #"/(?:console|workspace)/((?:org|wrk)_[A-Za-z0-9]+)"#,
            #"(?i)x-org-id\s*:\s*((?:org|wrk)_[A-Za-z0-9]+)"#,
            #"\b((?:org|wrk)_[A-Za-z0-9]{6,})\b"#
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern),
               let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
               let range = Range(match.range(at: 1), in: text) {
                return String(text[range])
            }
        }
        return nil
    }

    private static func extractCookieFromCurl(_ curl: String) -> String? {
        // 匹配 -H 'cookie: ...' / -H "Cookie: ..." / -b '...' / --cookie '...'
        let patterns = [
            #"(?i)(?:-H|--header)\s+'cookie\s*:\s*([^']+)'"#,
            #"(?i)(?:-H|--header)\s+"cookie\s*:\s*([^"]+)""#,
            #"(?:-b|--cookie)\s+'([^']+)'"#,
            #"(?:-b|--cookie)\s+"([^"]+)""#
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern),
               let match = regex.firstMatch(in: curl, range: NSRange(curl.startIndex..., in: curl)),
               let range = Range(match.range(at: 1), in: curl) {
                return String(curl[range]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return nil
    }

    private static func looksLikeLoginPage(_ data: Data) -> Bool {
        guard let text = String(data: data, encoding: .utf8) else { return false }
        let lower = text.lowercased()
        // 如果已包含额度字段则不判为登录页
        if lower.contains("rollingusage") || lower.contains("weeklyusage") || lower.contains("monthlyusage")
            || lower.contains("rolling_usage") || lower.contains("weekly_usage") {
            return false
        }
        return lower.contains("/auth/authorize") || lower.contains("sign in with github") || lower.contains("log in to opencode")
    }

    // MARK: - 响应解析（兼容 JSON / SolidStart SSR 嵌入式对象 / HTML 文本回退）

    static func parseGoResponse(_ data: Data, now: Date) -> ProviderQuotaSnapshot? {
        // 1) 优先尝试标准 JSON 响应
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let snap = parseJSONObject(obj, now: now) {
            return snap
        }

        guard let text = String(data: data, encoding: .utf8), !text.isEmpty else { return nil }

        // 2) SolidStart / Seroval SSR 嵌入的 JS 对象（如 rollingUsage:{status:"ok",resetInSec:1234,usagePercent:42}）
        if let snap = parseEmbeddedScript(text, now: now) {
            return snap
        }

        // 3) 兜底：从渲染后的 HTML 文本中提取窗口百分比
        return parseRenderedHTMLText(text, now: now)
    }

    private static func planDisplayName(for product: String?) -> String {
        switch product?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "go-plus": return "Go Plus"
        case "go-teams": return "Go Teams"
        default: return "Go"
        }
    }

    private static func parseJSONObject(_ obj: [String: Any], now: Date) -> ProviderQuotaSnapshot? {
        let planName = planDisplayName(for: obj["product"] as? String)
        let accessDict = obj["access"] as? [String: Any]
        if let meters = (accessDict?["meters"] as? [String: Any]) ?? (obj["meters"] as? [String: Any]) {
            let rollingDict = (meters["fiveHour"] as? [String: Any])
                ?? (meters["five_hour"] as? [String: Any])
                ?? (meters["rollingUsage"] as? [String: Any])
                ?? (meters["rolling_usage"] as? [String: Any])
                ?? (meters["rolling"] as? [String: Any])
            let weeklyDict = (meters["week"] as? [String: Any])
                ?? (meters["weekly"] as? [String: Any])
                ?? (meters["sevenDay"] as? [String: Any])
                ?? (meters["seven_day"] as? [String: Any])
                ?? (meters["weeklyUsage"] as? [String: Any])
                ?? (meters["weekly_usage"] as? [String: Any])
            let monthlyDict = (meters["month"] as? [String: Any])
                ?? (meters["monthly"] as? [String: Any])
                ?? (meters["thirtyDay"] as? [String: Any])
                ?? (meters["thirty_day"] as? [String: Any])
                ?? (meters["monthlyUsage"] as? [String: Any])
                ?? (meters["monthly_usage"] as? [String: Any])

            let w5 = rollingDict.flatMap { parseWindowDict($0, defaultSeconds: 18_000, now: now) }
            let w7 = weeklyDict.flatMap { parseWindowDict($0, defaultSeconds: 604_800, now: now) }
            let w30 = monthlyDict.flatMap { parseWindowDict($0, defaultSeconds: 2_592_000, now: now) }
            if w5 != nil || w7 != nil || w30 != nil {
                return makeSnapshot(fiveHour: w5, sevenDay: w7, thirtyDay: w30, planName: planName, now: now)
            }
        }

        let root = (obj["usage"] as? [String: Any])
            ?? (obj["data"] as? [String: Any])
            ?? (obj["go"] as? [String: Any])
            ?? obj

        let rollingDict = (root["rollingUsage"] as? [String: Any])
            ?? (root["rolling_usage"] as? [String: Any])
            ?? (root["rolling"] as? [String: Any])
            ?? (root["fiveHour"] as? [String: Any])
            ?? (root["five_hour"] as? [String: Any])

        let weeklyDict = (root["weeklyUsage"] as? [String: Any])
            ?? (root["weekly_usage"] as? [String: Any])
            ?? (root["weekly"] as? [String: Any])
            ?? (root["week"] as? [String: Any])
            ?? (root["sevenDay"] as? [String: Any])
            ?? (root["seven_day"] as? [String: Any])

        let monthlyDict = (root["monthlyUsage"] as? [String: Any])
            ?? (root["monthly_usage"] as? [String: Any])
            ?? (root["monthly"] as? [String: Any])
            ?? (root["month"] as? [String: Any])
            ?? (root["thirtyDay"] as? [String: Any])
            ?? (root["thirty_day"] as? [String: Any])

        let w5 = rollingDict.flatMap { parseWindowDict($0, defaultSeconds: 18_000, now: now) }
        let w7 = weeklyDict.flatMap { parseWindowDict($0, defaultSeconds: 604_800, now: now) }
        let w30 = monthlyDict.flatMap { parseWindowDict($0, defaultSeconds: 2_592_000, now: now) }

        guard w5 != nil || w7 != nil || w30 != nil else { return nil }
        return makeSnapshot(fiveHour: w5, sevenDay: w7, thirtyDay: w30, planName: planName, now: now)
    }

    private static func parseWindowDict(_ dict: [String: Any], defaultSeconds: Int, now: Date) -> QuotaWindow? {
        let usedPct: Int?
        if let u = extractPercent(dict["usagePercent"] ?? dict["usage_percent"] ?? dict["usedPercent"] ?? dict["used_percent"]) {
            usedPct = u
        } else if let rem = extractPercent(dict["remainingPercent"] ?? dict["remaining_percent"]) {
            usedPct = max(0, min(100, 100 - rem))
        } else if let frac = extractDouble(dict["remainingFraction"] ?? dict["remaining_fraction"]), frac >= 0, frac <= 1 {
            usedPct = max(0, min(100, Int((1.0 - frac) * 100.0 + 0.5)))
        } else if let usedMicro = extractDouble(dict["usedMicroCents"] ?? dict["used_micro_cents"]),
                  let limitMicro = extractDouble(dict["limitMicroCents"] ?? dict["limit_micro_cents"]),
                  limitMicro > 0 {
            usedPct = clampPercent((max(0.0, usedMicro) / limitMicro) * 100.0)
        } else {
            usedPct = nil
        }
        guard let used = usedPct else { return nil }

        var resetAt: Date?
        if let resetIn = extractDouble(dict["resetInSec"] ?? dict["reset_in_sec"] ?? dict["resetAfterSeconds"] ?? dict["reset_after_seconds"]),
           resetIn >= 0 {
            resetAt = now.addingTimeInterval(resetIn)
        } else if let ts = extractDouble(dict["resetAt"] ?? dict["reset_at"] ?? dict["resetsAt"] ?? dict["resets_at"]) {
            resetAt = ts > 10_000_000_000 ? Date(timeIntervalSince1970: ts / 1000.0) : Date(timeIntervalSince1970: ts)
        } else if let iso = (dict["resetsAt"] ?? dict["resets_at"] ?? dict["resetAt"] ?? dict["reset_at"] ?? dict["resetTime"] ?? dict["reset_time"]) as? String {
            resetAt = parseISO8601(iso)
        }

        return QuotaWindow(windowSeconds: defaultSeconds, usedPercent: used, resetAt: resetAt)
    }

    private static func parseEmbeddedScript(_ text: String, now: Date) -> ProviderQuotaSnapshot? {
        let w5 = extractJSWindow(in: text, keys: ["rollingUsage", "rolling_usage", "fiveHourUsage"], defaultSeconds: 18_000, now: now)
        let w7 = extractJSWindow(in: text, keys: ["weeklyUsage", "weekly_usage", "sevenDayUsage"], defaultSeconds: 604_800, now: now)
        let w30 = extractJSWindow(in: text, keys: ["monthlyUsage", "monthly_usage", "thirtyDayUsage"], defaultSeconds: 2_592_000, now: now)
        guard w5 != nil || w7 != nil || w30 != nil else { return nil }
        return makeSnapshot(fiveHour: w5, sevenDay: w7, thirtyDay: w30, now: now)
    }

    private static func extractJSWindow(in text: String, keys: [String], defaultSeconds: Int, now: Date) -> QuotaWindow? {
        for key in keys {
            // 匹配 rollingUsage:{...} 或 "rollingUsage":{...}（非贪婪至第一个 }）
            let pattern = #"(?:["']?)"# + NSRegularExpression.escapedPattern(for: key) + #"(?:["']?)\s*:\s*\{([^{}]{1,300})\}"#
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let bodyRange = Range(match.range(at: 1), in: text) else { continue }
            let body = String(text[bodyRange])

            let used: Int?
            if let pct = extractJSNumber(in: body, keys: ["usagePercent", "usage_percent", "usedPercent", "used_percent"]) {
                used = clampPercent(pct)
            } else if let rem = extractJSNumber(in: body, keys: ["remainingPercent", "remaining_percent"]) {
                used = max(0, min(100, 100 - clampPercent(rem)))
            } else {
                used = nil
            }
            guard let usedPct = used else { continue }

            var resetAt: Date?
            if let resetIn = extractJSNumber(in: body, keys: ["resetInSec", "reset_in_sec", "resetAfterSeconds", "reset_after_seconds"]),
               resetIn >= 0 {
                resetAt = now.addingTimeInterval(resetIn)
            } else if let ts = extractJSNumber(in: body, keys: ["resetAt", "reset_at", "resetsAt", "resets_at"]) {
                resetAt = ts > 10_000_000_000 ? Date(timeIntervalSince1970: ts / 1000.0) : Date(timeIntervalSince1970: ts)
            } else if let iso = extractJSString(in: body, keys: ["resetAt", "reset_at", "resetTime", "reset_time"]) {
                resetAt = parseISO8601(iso)
            }

            return QuotaWindow(windowSeconds: defaultSeconds, usedPercent: usedPct, resetAt: resetAt)
        }
        return nil
    }

    private static func parseRenderedHTMLText(_ html: String, now: Date) -> ProviderQuotaSnapshot? {
        // 去除 HTML 标签后按标签关键词附近匹配百分比（如 "5-hour usage 24%" / "Weekly usage 18%" / "Monthly usage 9%"）
        let stripped = html.replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        let w5 = extractTextWindow(in: stripped, labelPattern: #"(?:5[\s-]*hour|rolling)(?:\s+usage|\s+limit)?"#, defaultSeconds: 18_000)
        let w7 = extractTextWindow(in: stripped, labelPattern: #"(?:weekly|7[\s-]*day)(?:\s+usage|\s+limit)?"#, defaultSeconds: 604_800)
        let w30 = extractTextWindow(in: stripped, labelPattern: #"(?:monthly|30[\s-]*day)(?:\s+usage|\s+limit)?"#, defaultSeconds: 2_592_000)
        guard w5 != nil || w7 != nil || w30 != nil else { return nil }
        return makeSnapshot(fiveHour: w5, sevenDay: w7, thirtyDay: w30, now: now)
    }

    private static func extractTextWindow(in text: String, labelPattern: String, defaultSeconds: Int) -> QuotaWindow? {
        let pattern = #"(?i)"# + labelPattern + #"[^%]{0,40}?(\d{1,3}(?:\.\d+)?)\s*%"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let numRange = Range(match.range(at: 1), in: text),
              let val = Double(text[numRange]), val.isFinite else { return nil }
        return QuotaWindow(windowSeconds: defaultSeconds, usedPercent: clampPercent(val), resetAt: nil)
    }

    private static func makeSnapshot(fiveHour: QuotaWindow?,
                                     sevenDay: QuotaWindow?,
                                     thirtyDay: QuotaWindow?,
                                     planName: String = "Go",
                                     source: String = "opencode-web",
                                     now: Date) -> ProviderQuotaSnapshot {
        let pool = QuotaPool(
            id: "opencode-go",
            displayName: "OpenCode Go",
            fiveHour: fiveHour,
            sevenDay: sevenDay,
            thirtyDay: thirtyDay
        )
        return ProviderQuotaSnapshot(
            provider: .opencodeGo,
            status: .ok,
            pools: [pool],
            planName: planName,
            fetchedAt: now,
            source: source,
            lastError: nil
        )
    }

    // MARK: - 数值/时间提取辅助

    private static func extractJSNumber(in body: String, keys: [String]) -> Double? {
        for key in keys {
            let pattern = #"(?:["']?)"# + NSRegularExpression.escapedPattern(for: key) + #"(?:["']?)\s*:\s*(-?\d+(?:\.\d+)?)"#
            if let regex = try? NSRegularExpression(pattern: pattern),
               let match = regex.firstMatch(in: body, range: NSRange(body.startIndex..., in: body)),
               let r = Range(match.range(at: 1), in: body),
               let v = Double(body[r]), v.isFinite {
                return v
            }
        }
        return nil
    }

    private static func extractJSString(in body: String, keys: [String]) -> String? {
        for key in keys {
            let pattern = #"(?:["']?)"# + NSRegularExpression.escapedPattern(for: key) + #"(?:["']?)\s*:\s*["']([^"']+)["']"#
            if let regex = try? NSRegularExpression(pattern: pattern),
               let match = regex.firstMatch(in: body, range: NSRange(body.startIndex..., in: body)),
               let r = Range(match.range(at: 1), in: body) {
                return String(body[r])
            }
        }
        return nil
    }

    private static func extractPercent(_ value: Any?) -> Int? {
        guard let d = extractDouble(value) else { return nil }
        return clampPercent(d)
    }

    private static func clampPercent(_ d: Double) -> Int {
        guard d.isFinite else { return 0 }
        return max(0, min(100, Int(d.rounded())))
    }

    private static func extractDouble(_ value: Any?) -> Double? {
        // 用 CFBoolean 类型判定拒绝布尔量：NSNumber(0/1) 会桥接成 Bool，直接 `is Bool` 会误杀 0%/1% 的合法百分比（同 CodexQuotaProbe.number 口径）。
        if let num = value as? NSNumber, CFGetTypeID(num) == CFBooleanGetTypeID() { return nil }
        if let num = value as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() { return nil }
            let d = num.doubleValue
            return d.isFinite ? d : nil
        }
        if let str = value as? String, let d = Double(str.trimmingCharacters(in: .whitespaces)), d.isFinite {
            return d
        }
        return nil
    }

    private static func parseISO8601(_ str: String) -> Date? {
        let f1 = ISO8601DateFormatter()
        f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f1.date(from: str) { return d }
        let f2 = ISO8601DateFormatter()
        f2.formatOptions = [.withInternetDateTime]
        return f2.date(from: str)
    }
}
