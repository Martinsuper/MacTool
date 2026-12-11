import Foundation

protocol CodexQuotaProbing: Sendable {
    func fetch(now: Date) async -> ProviderQuotaSnapshot
}

/// GPT / Codex 额度探测：L1 codex app-server JSON-RPC -> L2 ~/.codex/auth.json + wham/usage -> L3 ~/.codex/sessions JSONL。
final class CodexQuotaProbe: CodexQuotaProbing, @unchecked Sendable {
    private let runner: QuotaProcessRunning
    private let http: QuotaHTTPFetching
    private let codexHome: URL
    private let binarySearchPaths: [String]
    private let usageURL: URL

    init(runner: QuotaProcessRunning = SystemProcessRunner(),
         http: QuotaHTTPFetching = SystemHTTPFetcher(),
         codexHome: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex", isDirectory: true),
         binarySearchPaths: [String]? = nil,
         usageURL: URL = URL(string: "https://chatgpt.com/backend-api/wham/usage")!) {
        self.runner = runner
        self.http = http
        self.codexHome = codexHome
        self.usageURL = usageURL
        if let binarySearchPaths {
            self.binarySearchPaths = binarySearchPaths
        } else {
            // 只用固定已知安装路径，不再纳入 PATH：环境 PATH 可被项目脚本/工具链插队，
            // 会以用户身份执行到非预期二进制（同用户防御纵深）。
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            self.binarySearchPaths = [
                "/opt/homebrew/bin/codex",
                "/usr/local/bin/codex",
                "\(home)/.npm-global/bin/codex",
                "\(home)/.local/bin/codex",
                "\(home)/.bun/bin/codex"
            ]
        }
    }

    func fetch(now: Date = Date()) async -> ProviderQuotaSnapshot {
        if let appServer = await fetchViaAppServer(now: now) {
            return appServer
        }
        if let wham = await fetchViaWhamAPI(now: now) {
            return wham
        }
        if let offline = fetchViaSessionLogs(now: now) {
            return offline
        }
        return .unavailable(.gpt, reason: "未检测到 Codex 登录态")
    }

    // MARK: - L1: codex app-server JSON-RPC (NDJSON over stdio)

    private func resolveCodexBinary() -> String? {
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

    private func fetchViaAppServer(now: Date) async -> ProviderQuotaSnapshot? {
        guard let binary = resolveCodexBinary() else { return nil }
        let lines = [
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"clientInfo\":{\"name\":\"AIVoiceInput\",\"version\":\"1.5.0\"}}}",
            "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\",\"params\":{}}",
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"account/rateLimits/read\",\"params\":{}}"
        ].joined(separator: "\n") + "\n"
        guard let output = try? await runner.run(
            executable: binary,
            arguments: ["app-server", "--listen", "stdio://"],
            stdinData: Data(lines.utf8),
            timeout: 6.0
        ) else { return nil }
        return Self.parseAppServerOutput(output.stdout, now: now)
    }

    static func parseAppServerOutput(_ data: Data, now: Date = Date()) -> ProviderQuotaSnapshot? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        for rawLine in text.split(whereSeparator: \.isNewline) {
            guard let lineData = rawLine.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else { continue }
            let idVal = (obj["id"] as? Int) ?? (obj["id"] as? NSNumber)?.intValue
            guard idVal == 2, let result = obj["result"] as? [String: Any] else { continue }
            let limits = (result["rateLimits"] as? [String: Any])
                ?? (result["rate_limits"] as? [String: Any])
                ?? result
            if let snapshot = buildSnapshot(fromRateLimitObject: limits, planName: result["planType"] as? String ?? limits["planType"] as? String,
                                            status: .ok, source: "app-server", fetchedAt: now, now: now) {
                return snapshot
            }
        }
        return nil
    }

    // MARK: - L2: ~/.codex/auth.json + chatgpt.com/backend-api/wham/usage

    struct CodexCredentials {
        let accessToken: String
        let accountID: String?
    }

    static func loadCredentials(from authFile: URL) -> CodexCredentials? {
        guard let data = try? Data(contentsOf: authFile),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let tokens = obj["tokens"] as? [String: Any]
        let rawToken = (tokens?["access_token"] as? String)
            ?? (obj["access_token"] as? String)
            ?? (tokens?["accessToken"] as? String)
        let token = rawToken?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let token, !token.isEmpty else { return nil }
        let rawAccountID = (tokens?["account_id"] as? String)
            ?? (obj["account_id"] as? String)
        let accountID = rawAccountID?.trimmingCharacters(in: .whitespacesAndNewlines)
        return CodexCredentials(accessToken: token, accountID: (accountID?.isEmpty == false) ? accountID : nil)
    }

    private func fetchViaWhamAPI(now: Date) async -> ProviderQuotaSnapshot? {
        let authFile = codexHome.appendingPathComponent("auth.json")
        guard let creds = Self.loadCredentials(from: authFile) else { return nil }
        var headers = [
            "Authorization": "Bearer \(creds.accessToken)",
            "Accept": "application/json",
            "User-Agent": "AIVoiceInput/1.5.0"
        ]
        if let accountID = creds.accountID, !accountID.isEmpty {
            headers["ChatGPT-Account-Id"] = accountID
        }
        guard let resp = try? await http.request(url: usageURL, method: "GET", headers: headers,
                                                 body: nil, timeout: 8.0, allowLoopbackSelfSigned: false),
              (200..<300).contains(resp.statusCode) else { return nil }
        return Self.parseWhamUsageResponse(resp.body, now: now)
    }

    static func parseWhamUsageResponse(_ data: Data, now: Date = Date()) -> ProviderQuotaSnapshot? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let planName = obj["plan_type"] as? String
        let rateLimit = (obj["rate_limit"] as? [String: Any]) ?? obj
        return buildSnapshot(fromRateLimitObject: rateLimit, planName: planName,
                             status: .ok, source: "wham/usage", fetchedAt: now, now: now)
    }

    // MARK: - L3: ~/.codex/sessions/ recursive JSONL fallback

    func fetchViaSessionLogs(now: Date = Date()) -> ProviderQuotaSnapshot? {
        let sessionsDir = codexHome.appendingPathComponent("sessions", isDirectory: true)
        return Self.scanSessionLogs(in: sessionsDir, now: now)
    }

    static func scanSessionLogs(in sessionsDir: URL, now: Date = Date()) -> ProviderQuotaSnapshot? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: sessionsDir.path),
              let enumerator = fm.enumerator(at: sessionsDir,
                                             includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
                                             options: [.skipsHiddenFiles]) else { return nil }
        var candidates: [(url: URL, mtime: Date)] = []
        for case let fileURL as URL in enumerator {
            guard fileURL.pathExtension == "jsonl" else { continue }
            let values = try? fileURL.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
            guard values?.isRegularFile == true else { continue }
            candidates.append((fileURL, values?.contentModificationDate ?? .distantPast))
        }
        candidates.sort { $0.mtime > $1.mtime }
        let maxTailBytes: UInt64 = 1_048_576
        for item in candidates.prefix(5) {
            guard let text = readTailUTF8(from: item.url, maxBytes: maxTailBytes) else { continue }
            for rawLine in text.split(whereSeparator: \.isNewline).reversed() {
                if let snap = parseSessionJSONLLine(String(rawLine), fallbackDate: item.mtime, now: now) {
                    return snap
                }
            }
        }
        return nil
    }

    private static func readTailUTF8(from url: URL, maxBytes: UInt64) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let fileSize = (try? handle.seekToEnd()) ?? 0
        let truncated = fileSize > maxBytes
        if truncated {
            try? handle.seek(toOffset: fileSize - maxBytes)
        } else {
            try? handle.seek(toOffset: 0)
        }
        guard let data = try? handle.readToEnd(), !data.isEmpty else { return nil }
        if truncated, let newlineIdx = data.firstIndex(of: 0x0A) {
            let tail = data[data.index(after: newlineIdx)...]
            return String(bytes: tail, encoding: .utf8) ?? ""
        }
        return String(bytes: data, encoding: .utf8) ?? ""
    }

    static func parseSessionJSONLLine(_ line: String, fallbackDate: Date, now: Date = Date()) -> ProviderQuotaSnapshot? {
        guard line.contains("rate_limits") || line.contains("rateLimits"),
              let data = line.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let payload = obj["payload"] as? [String: Any]
        let limits = (obj["rate_limits"] as? [String: Any])
            ?? (obj["rateLimits"] as? [String: Any])
            ?? (payload?["rate_limits"] as? [String: Any])
            ?? (payload?["rateLimits"] as? [String: Any])
        guard let limits else { return nil }
        let stamp = parseDate(obj["timestamp"]) ?? parseDate(payload?["timestamp"]) ?? fallbackDate
        return buildSnapshot(fromRateLimitObject: limits, planName: nil,
                             status: .cached, source: "sessions", fetchedAt: stamp, now: now)
    }

    // MARK: - Shared Window Classification

    private static func buildSnapshot(fromRateLimitObject obj: [String: Any],
                                      planName: String?,
                                      status: ProviderQuotaStatus,
                                      source: String,
                                      fetchedAt: Date,
                                      now: Date) -> ProviderQuotaSnapshot? {
        var windows: [QuotaWindow] = []
        let keys = ["primary_window", "secondary_window", "primary", "secondary"]
        for key in keys {
            if let dict = obj[key] as? [String: Any],
               let win = parseWindow(dict, now: now, fallbackKey: key) {
                windows.append(win)
            }
        }
        guard !windows.isEmpty else { return nil }
        var fiveHour: QuotaWindow?
        var sevenDay: QuotaWindow?
        for win in windows {
            if win.windowSeconds <= 43_200 {
                if fiveHour == nil { fiveHour = win }
            } else {
                if sevenDay == nil { sevenDay = win }
            }
        }
        if fiveHour == nil && sevenDay == nil { return nil }
        let pool = QuotaPool(id: "codex-primary", displayName: "Codex", fiveHour: fiveHour, sevenDay: sevenDay)
        return ProviderQuotaSnapshot(
            provider: .gpt,
            status: status,
            pools: [pool],
            planName: planName,
            fetchedAt: fetchedAt,
            source: source,
            lastError: nil)
    }

    private static func parseWindow(_ dict: [String: Any], now: Date, fallbackKey: String) -> QuotaWindow? {
        let usedRaw = number(dict["used_percent"]) ?? number(dict["usedPercent"])
        let remainingRaw = number(dict["remaining_percent"]) ?? number(dict["remainingPercent"])
        let usedPercent: Int
        if let usedRaw {
            usedPercent = Int(max(0.0, min(100.0, usedRaw)).rounded())
        } else if let remainingRaw {
            usedPercent = 100 - Int(max(0.0, min(100.0, remainingRaw)).rounded())
        } else {
            return nil
        }

        let maxSeconds = Double(365 * 86_400)
        let windowSeconds: Int
        if let sec = number(dict["limit_window_seconds"]) ?? number(dict["limitWindowSeconds"]) {
            windowSeconds = Int(max(0.0, min(maxSeconds, sec)))
        } else if let mins = number(dict["window_duration_mins"]) ?? number(dict["windowDurationMins"]) ?? number(dict["window_minutes"]) {
            windowSeconds = Int(max(0.0, min(maxSeconds / 60.0, mins))) * 60
        } else {
            windowSeconds = fallbackKey.contains("secondary") ? 604_800 : 18_000
        }

        var resetAt: Date? = parseDate(dict["reset_at"] ?? dict["resets_at"] ?? dict["resetsAt"] ?? dict["resetAt"])
        if resetAt == nil, let afterSec = number(dict["reset_after_seconds"] ?? dict["resetAfterSeconds"]),
           afterSec >= 0, afterSec <= maxSeconds {
            resetAt = now.addingTimeInterval(afterSec)
        }
        return QuotaWindow(windowSeconds: windowSeconds, usedPercent: usedPercent, resetAt: resetAt)
    }

    private static func number(_ value: Any?) -> Double? {
        guard let value else { return nil }
        if let n = value as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
            let d = n.doubleValue
            return d.isFinite ? d : nil
        }
        if let d = value as? Double { return d.isFinite ? d : nil }
        if let i = value as? Int { return Double(i) }
        if let s = value as? String, let d = Double(s), d.isFinite { return d }
        return nil
    }

    private static func parseDate(_ value: Any?) -> Date? {
        if let epoch = number(value), epoch > 0 {
            let seconds = epoch > 10_000_000_000 ? epoch / 1000.0 : epoch
            guard seconds.isFinite, seconds <= 4_102_444_800 else { return nil } // <= 2100-01-01
            return Date(timeIntervalSince1970: seconds)
        }
        if let str = value as? String {
            let f1 = ISO8601DateFormatter()
            f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let d = f1.date(from: str) { return d }
            let f2 = ISO8601DateFormatter()
            f2.formatOptions = [.withInternetDateTime]
            return f2.date(from: str)
        }
        return nil
    }
}
