import Foundation

struct AntigravityProcessInfo: Equatable, Sendable {
    let pid: Int32
    let csrfToken: String
    let candidatePorts: [Int]
}

protocol AntigravityProcessDiscovering: Sendable {
    func discover() async -> [AntigravityProcessInfo]
}

protocol AntigravityQuotaProbing: Sendable {
    func fetch(now: Date) async -> ProviderQuotaSnapshot
}

/// 扫描运行中的 Antigravity language_server 进程及其全部 loopback LISTEN 端口。
final class SystemAntigravityDiscovery: AntigravityProcessDiscovering, @unchecked Sendable {
    private let runner: QuotaProcessRunning

    init(runner: QuotaProcessRunning = SystemProcessRunner()) {
        self.runner = runner
    }

    func discover() async -> [AntigravityProcessInfo] {
        guard let psOut = try? await runner.run(executable: "/bin/ps", arguments: ["-xww", "-o", "pid=,command="],
                                                stdinData: nil, timeout: 2.0),
              let psText = String(data: psOut.stdout, encoding: .utf8) else { return [] }
        let matched = Self.parseProcessListing(psText)
        var results: [AntigravityProcessInfo] = []
        for item in matched {
            var ports: [Int] = []
            if let lsofOut = try? await runner.run(
                executable: "/usr/sbin/lsof",
                arguments: ["-nP", "-a", "-p", "\(item.pid)", "-iTCP", "-sTCP:LISTEN"],
                stdinData: nil,
                timeout: 2.0
            ), let lsofText = String(data: lsofOut.stdout, encoding: .utf8) {
                ports.append(contentsOf: Self.parseListeningPorts(lsofText))
            }
            if let fallback = item.extensionPort, !ports.contains(fallback) {
                ports.append(fallback)
            }
            if !ports.isEmpty {
                results.append(AntigravityProcessInfo(pid: item.pid, csrfToken: item.csrfToken, candidatePorts: ports))
            }
        }
        return results
    }

    struct ParsedProcess: Equatable {
        let pid: Int32
        let csrfToken: String
        let extensionPort: Int?
    }

    static func parseProcessListing(_ psText: String) -> [ParsedProcess] {
        var out: [ParsedProcess] = []
        for rawLine in psText.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            let lower = line.lowercased()
            guard lower.contains("language_server"),
                  lower.contains("--csrf_token"),
                  (lower.contains("antigravity") || lower.contains("gemini")
                   || lower.contains("--app_data_dir") || lower.contains("cloud_code")) else {
                continue
            }
            let parts = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard parts.count == 2, let pid = Int32(parts[0]) else { continue }
            let cmd = String(parts[1])
            guard let token = extractFlag("--csrf_token", from: cmd), !token.isEmpty else { continue }
            let extPort = extractFlag("--extension_server_port", from: cmd).flatMap(Int.init)
            out.append(ParsedProcess(pid: pid, csrfToken: token, extensionPort: extPort))
        }
        return out
    }

    static func parseListeningPorts(_ lsofText: String) -> [Int] {
        var ports: [Int] = []
        let regex = try? NSRegularExpression(pattern: #"(?:127\.0\.0\.1|localhost|\[::1\]|\*):(\d+)\s+\(LISTEN\)"#)
        for rawLine in lsofText.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            guard let regex else { continue }
            let range = NSRange(line.startIndex..., in: line)
            guard let match = regex.firstMatch(in: line, range: range),
                  let portRange = Range(match.range(at: 1), in: line),
                  let port = Int(line[portRange]), (1...65535).contains(port) else { continue }
            if !ports.contains(port) { ports.append(port) }
        }
        return ports
    }

    private static func extractFlag(_ flag: String, from command: String) -> String? {
        var searchStart = command.startIndex
        while let range = command.range(of: flag, range: searchStart..<command.endIndex) {
            searchStart = range.upperBound
            if range.lowerBound > command.startIndex {
                let prev = command[command.index(before: range.lowerBound)]
                guard prev.isWhitespace else { continue }
            }
            let after = command[range.upperBound...]
            if after.first == "=" {
                let value = after.dropFirst().prefix { !$0.isWhitespace }
                let cleaned = String(value).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                return cleaned.isEmpty ? nil : cleaned
            }
            guard let firstAfter = after.first, firstAfter.isWhitespace else { continue }
            let trimmed = after.drop { $0.isWhitespace }
            let value = trimmed.prefix { !$0.isWhitespace }
            let cleaned = String(value).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            if cleaned.isEmpty || cleaned.hasPrefix("-") { return nil }
            return cleaned
        }
        return nil
    }
}

/// 反重力（Antigravity）额度探测：L1 官方 agy CLI (`agy --print /usage --output-format json`) -> L2 本机 language_server ConnectRPC。
final class AntigravityQuotaProbe: AntigravityQuotaProbing, @unchecked Sendable {
    private let discovery: AntigravityProcessDiscovering
    private let http: QuotaHTTPFetching
    private let runner: QuotaProcessRunning
    private let agySearchPaths: [String]
    private let lock = NSLock()
    private var lastWorkingPort: Int?

    init(discovery: AntigravityProcessDiscovering = SystemAntigravityDiscovery(),
         http: QuotaHTTPFetching = SystemHTTPFetcher(),
         runner: QuotaProcessRunning = SystemProcessRunner(),
         agySearchPaths: [String]? = nil) {
        self.discovery = discovery
        self.http = http
        self.runner = runner
        if let agySearchPaths {
            self.agySearchPaths = agySearchPaths
        } else {
            // 只用固定已知安装路径，不再纳入 PATH（防路径插队执行非预期二进制）。
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            self.agySearchPaths = [
                "\(home)/.local/bin/agy",
                "\(home)/.gemini/bin/agy",
                "/opt/homebrew/bin/agy",
                "/usr/local/bin/agy"
            ]
        }
    }

    private func resolveAgyBinary() -> String? {
        let fm = FileManager.default
        var seen = Set<String>()
        for path in agySearchPaths where seen.insert(path).inserted {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue, fm.isExecutableFile(atPath: path) {
                return path
            }
        }
        return nil
    }

    private func fetchViaAgyCLI(now: Date) async -> ProviderQuotaSnapshot? {
        guard let binary = resolveAgyBinary() else { return nil }
        guard let output = try? await runner.run(
            executable: binary,
            arguments: ["--print", "/usage", "--output-format", "json", "--print-timeout", "15s"],
            stdinData: nil,
            timeout: 18.0
        ) else {
            Log.line("[quota:agy] agy CLI 执行失败或超时")
            return nil
        }
        return Self.parseAgyCLIOutput(output.stdout, now: now)
    }

    static func parseAgyCLIOutput(_ data: Data, now: Date = Date()) -> ProviderQuotaSnapshot? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let command = obj["command"] as? [String: Any]
        let payload = (command?["data"] as? [String: Any]) ?? (obj["data"] as? [String: Any]) ?? obj
        guard let groups = payload["groups"] as? [[String: Any]], !groups.isEmpty else { return nil }

        var pools: [QuotaPool] = []
        var seenIDs = Set<String>()
        for (idx, group) in groups.enumerated() {
            let rawName = (group["name"] as? String) ?? "模型池 \(idx + 1)"
            guard let buckets = group["buckets"] as? [[String: Any]], !buckets.isEmpty else { continue }
            var fiveHour: QuotaWindow?
            var sevenDay: QuotaWindow?
            var poolID: String?
            for bucket in buckets {
                guard let frac = extractRemainingFraction(bucket) else { continue }
                let usedPct = Int(((1.0 - max(0.0, min(1.0, frac))) * 100.0).rounded())
                let resetAt = parseISO8601(bucket["reset_time"] as? String ?? bucket["resetTime"] as? String)
                let win = (bucket["window"] as? String ?? bucket["id"] as? String ?? "").lowercased()
                if poolID == nil, let bid = bucket["id"] as? String {
                    poolID = bid
                        .replacingOccurrences(of: "-weekly", with: "")
                        .replacingOccurrences(of: "-5h", with: "")
                }
                let isWeekly = win.contains("week") || win.contains("7d")
                    || (win.isEmpty && (resetAt?.timeIntervalSince(now) ?? 0) > 43_200)
                if isWeekly {
                    if sevenDay == nil {
                        sevenDay = QuotaWindow(windowSeconds: 604_800, usedPercent: usedPct, resetAt: resetAt)
                    }
                } else {
                    if fiveHour == nil {
                        fiveHour = QuotaWindow(windowSeconds: 18_000, usedPercent: usedPct, resetAt: resetAt)
                    }
                }
            }
            if fiveHour != nil || sevenDay != nil {
                let baseID = poolID ?? rawName.lowercased().replacingOccurrences(of: " ", with: "-")
                let id = seenIDs.insert(baseID).inserted ? baseID : "\(baseID)-\(idx)"
                let displayName = friendlyGroupDisplayName(rawName, id: id)
                pools.append(QuotaPool(id: id, displayName: displayName, fiveHour: fiveHour, sevenDay: sevenDay))
            }
        }
        guard !pools.isEmpty else { return nil }
        return ProviderQuotaSnapshot(
            provider: .antigravity,
            status: .ok,
            pools: pools,
            planName: nil,
            fetchedAt: now,
            source: "agy-cli",
            lastError: nil)
    }

    private static func friendlyGroupDisplayName(_ rawName: String, id: String) -> String {
        let lower = (rawName + " " + id).lowercased()
        if lower.contains("gemini") && lower.contains("flash") { return "Gemini Flash" }
        if lower.contains("gemini") { return "Gemini" }
        if lower.contains("claude") || lower.contains("3p") || lower.contains("gpt") { return "Claude / GPT" }
        return rawName
    }

    func fetch(now: Date = Date()) async -> ProviderQuotaSnapshot {
        if let cliSnap = await fetchViaAgyCLI(now: now) {
            return cliSnap
        }
        let processes = await discovery.discover()
        guard !processes.isEmpty else {
            Log.line("[quota:agy] 未发现 agy CLI 有效输出或运行中的 language_server 进程")
            return .unavailable(.antigravity, reason: "Antigravity 未运行")
        }
        let deadline = Date().addingTimeInterval(6.0)
        let preferredPort = lock.withLock { lastWorkingPort }

        for proc in processes {
            var ports = proc.candidatePorts
            if let preferredPort, let idx = ports.firstIndex(of: preferredPort), idx > 0 {
                ports.remove(at: idx)
                ports.insert(preferredPort, at: 0)
            }
            for port in ports {
                if Date() >= deadline { break }
                if let snap = await probePort(port, csrfToken: proc.csrfToken, deadline: deadline, now: now) {
                    lock.withLock { lastWorkingPort = port }
                    return snap
                }
            }
        }
        Log.line("[quota:agy] 探测 \(processes.count) 个进程端口均未返回有效额度")
        return .unavailable(.antigravity, reason: "未读取到 Antigravity 额度接口")
    }

    private func probePort(_ port: Int, csrfToken: String, deadline: Date, now: Date) async -> ProviderQuotaSnapshot? {
        let headers = [
            "Content-Type": "application/json",
            "Connect-Protocol-Version": "1",
            "X-Codeium-Csrf-Token": csrfToken
        ]
        let emptyBody = Data("{}".utf8)
        let metadataBody = Data("{\"metadata\":{\"ideName\":\"antigravity\",\"extensionName\":\"antigravity\",\"locale\":\"en\"}}".utf8)
        let endpoints: [(path: String, body: Data)] = [
            ("/exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary", emptyBody),
            ("/exa.language_server_pb.LanguageServerService/GetUserStatus", metadataBody),
            ("/exa.language_server_pb.LanguageServerService/GetCommandModelConfigs", metadataBody)
        ]
        for scheme in ["https", "http"] {
            for item in endpoints {
                let remaining = deadline.timeIntervalSinceNow
                guard remaining > 0.2 else { return nil }
                guard let url = URL(string: "\(scheme)://127.0.0.1:\(port)\(item.path)") else { continue }
                guard let resp = try? await http.request(
                    url: url, method: "POST", headers: headers, body: item.body,
                    timeout: min(2.0, remaining), allowLoopbackSelfSigned: true
                ) else {
                    break // 当前 scheme 不可达，尝试下一种 scheme
                }
                guard (200..<300).contains(resp.statusCode) else { continue }
                if let snap = Self.parseResponse(resp.body, now: now) {
                    return snap
                }
            }
        }
        return nil
    }

    static func parseResponse(_ data: Data, now: Date = Date()) -> ProviderQuotaSnapshot? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let summary = parseQuotaSummary(obj, now: now) { return summary }
        return parseUserStatus(obj, now: now)
    }

    /// 解析 RetrieveUserQuotaSummary / 新版 GetUserStatus 的 quotas[].limits[] 分组结构。
    static func parseQuotaSummary(_ obj: [String: Any], now: Date = Date()) -> ProviderQuotaSnapshot? {
        let userStatus = obj["userStatus"] as? [String: Any]
        let quotas = (obj["quotas"] as? [[String: Any]])
            ?? (userStatus?["quotas"] as? [[String: Any]])
            ?? ((obj["quotaSummary"] as? [String: Any])?["quotas"] as? [[String: Any]])
        guard let quotas, !quotas.isEmpty else { return nil }

        var pools: [QuotaPool] = []
        var seenIDs = Set<String>()
        for (idx, item) in quotas.enumerated() {
            let baseID = (item["id"] as? String)
                ?? (item["groupId"] as? String)
                ?? (item["modelGroupId"] as? String)
                ?? "pool-\(idx)"
            let id = seenIDs.insert(baseID).inserted ? baseID : "\(baseID)-\(idx)"
            let name = (item["displayName"] as? String)
                ?? (item["label"] as? String)
                ?? friendlyPoolName(id: id)
            guard let limits = item["limits"] as? [[String: Any]], !limits.isEmpty else { continue }
            var fiveHour: QuotaWindow?
            var sevenDay: QuotaWindow?
            for lim in limits {
                guard let frac = extractRemainingFraction(lim) else { continue }
                let usedPct = Int(((1.0 - max(0.0, min(1.0, frac))) * 100.0).rounded())
                let resetAt = parseISO8601(lim["resetTime"] as? String ?? lim["resetAt"] as? String)
                let wt = (lim["windowType"] as? String ?? lim["type"] as? String ?? "").uppercased()
                let isWeekly = wt.contains("WEEK") || wt.contains("7D") || wt.contains("LONG")
                    || (wt.isEmpty && (resetAt?.timeIntervalSince(now) ?? 0) > 43_200)
                if isWeekly {
                    if sevenDay == nil {
                        sevenDay = QuotaWindow(windowSeconds: 604_800, usedPercent: usedPct, resetAt: resetAt)
                    }
                } else {
                    if fiveHour == nil {
                        fiveHour = QuotaWindow(windowSeconds: 18_000, usedPercent: usedPct, resetAt: resetAt)
                    }
                }
            }
            if fiveHour != nil || sevenDay != nil {
                pools.append(QuotaPool(id: id, displayName: name, fiveHour: fiveHour, sevenDay: sevenDay))
            }
        }
        guard !pools.isEmpty else { return nil }
        let planName = (userStatus?["planStatus"] as? [String: Any])?["planInfo"]
            .flatMap { ($0 as? [String: Any])?["planName"] as? String }
        return ProviderQuotaSnapshot(
            provider: .antigravity,
            status: .ok,
            pools: pools,
            planName: planName,
            fetchedAt: now,
            source: "language_server",
            lastError: nil)
    }

    /// 兼容 GetUserStatus 的 userStatus.cascadeModelConfigData.clientModelConfigs[] 模型列表结构。
    static func parseUserStatus(_ obj: [String: Any], now: Date = Date()) -> ProviderQuotaSnapshot? {
        let userStatus = (obj["userStatus"] as? [String: Any]) ?? obj
        let cascade = userStatus["cascadeModelConfigData"] as? [String: Any]
        guard let configs = (cascade?["clientModelConfigs"] as? [[String: Any]])
            ?? (obj["clientModelConfigs"] as? [[String: Any]]), !configs.isEmpty else {
            return nil
        }
        struct Bucket {
            let id: String
            let name: String
            var fiveHour: QuotaWindow?
            var sevenDay: QuotaWindow?
        }
        var order: [String] = []
        var buckets: [String: Bucket] = [:]

        for cfg in configs {
            guard let quotaInfo = cfg["quotaInfo"] as? [String: Any],
                  let frac = extractRemainingFraction(quotaInfo) else { continue }
            let label = (cfg["label"] as? String)
                ?? ((cfg["modelOrAlias"] as? [String: Any])?["model"] as? String)
                ?? "Unknown"
            let (bucketID, bucketName) = classifyModelFamily(label)
            if buckets[bucketID] == nil {
                order.append(bucketID)
                buckets[bucketID] = Bucket(id: bucketID, name: bucketName, fiveHour: nil, sevenDay: nil)
            }
            let usedPct = Int(((1.0 - max(0.0, min(1.0, frac))) * 100.0).rounded())
            let resetAt = parseISO8601(quotaInfo["resetTime"] as? String)
            let isWeekly = (resetAt?.timeIntervalSince(now) ?? 0) > 43_200
            let window = QuotaWindow(windowSeconds: isWeekly ? 604_800 : 18_000, usedPercent: usedPct, resetAt: resetAt)
            if isWeekly {
                if let existing = buckets[bucketID]?.sevenDay {
                    if window.usedPercent > existing.usedPercent { buckets[bucketID]?.sevenDay = window }
                } else {
                    buckets[bucketID]?.sevenDay = window
                }
            } else {
                if let existing = buckets[bucketID]?.fiveHour {
                    if window.remainingPercent < existing.remainingPercent { buckets[bucketID]?.fiveHour = window }
                } else {
                    buckets[bucketID]?.fiveHour = window
                }
            }
        }
        let pools: [QuotaPool] = order.compactMap { key in
            guard let b = buckets[key], b.fiveHour != nil || b.sevenDay != nil else { return nil }
            return QuotaPool(id: b.id, displayName: b.name, fiveHour: b.fiveHour, sevenDay: b.sevenDay)
        }
        guard !pools.isEmpty else { return nil }
        let planName = ((userStatus["planStatus"] as? [String: Any])?["planInfo"] as? [String: Any])?["planName"] as? String
        return ProviderQuotaSnapshot(
            provider: .antigravity,
            status: .ok,
            pools: pools,
            planName: planName,
            fetchedAt: now,
            source: "language_server",
            lastError: nil)
    }

    private static func extractRemainingFraction(_ dict: [String: Any]) -> Double? {
        for key in ["remainingFraction", "remaining_fraction"] {
            guard let raw = dict[key] else { continue }
            if let n = raw as? NSNumber {
                if CFGetTypeID(n) == CFBooleanGetTypeID() { continue }
                let d = n.doubleValue
                if d.isFinite { return d }
            } else if let d = raw as? Double, d.isFinite {
                return d
            }
        }
        return nil
    }

    private static func classifyModelFamily(_ label: String) -> (String, String) {
        let lower = label.lowercased()
        if lower.contains("gemini") && lower.contains("flash") {
            return ("gemini-flash", "Gemini Flash")
        }
        if lower.contains("gemini") {
            return ("gemini-pro", "Gemini Pro")
        }
        if lower.contains("claude") || lower.contains("gpt") || lower.contains("o3") || lower.contains("o4") {
            return ("claude-gpt", "Claude / GPT")
        }
        return ("other", "其他模型")
    }

    private static func friendlyPoolName(id: String) -> String {
        let lower = id.lowercased()
        if lower.contains("gemini") && lower.contains("flash") { return "Gemini Flash" }
        if lower.contains("gemini") { return "Gemini" }
        if lower.contains("3p") || lower.contains("claude") || lower.contains("gpt") { return "Claude / GPT" }
        return id
    }

    private static func parseISO8601(_ str: String?) -> Date? {
        guard let str, !str.isEmpty else { return nil }
        let f1 = ISO8601DateFormatter()
        f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f1.date(from: str) { return d }
        let f2 = ISO8601DateFormatter()
        f2.formatOptions = [.withInternetDateTime]
        return f2.date(from: str)
    }
}
