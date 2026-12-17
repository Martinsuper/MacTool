import Foundation
import SwiftUI

enum QuotaProvider: String, Codable, CaseIterable, Identifiable, Sendable {
    case gpt
    case antigravity
    case opencodeGo = "opencode_go"

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .gpt: return "GPT"
        case .antigravity: return "Gemini"
        case .opencodeGo: return "OpenCode Go"
        }
    }

    var detailTitle: String {
        switch self {
        case .gpt: return "GPT（Codex）"
        case .antigravity: return "Gemini（Antigravity）"
        case .opencodeGo: return "OpenCode Go"
        }
    }

    /// 菜单栏等窄处用的短名（OpenCode Go 略去 Go，避免拉宽菜单栏）。
    var shortName: String {
        switch self {
        case .gpt: return "GPT"
        case .antigravity: return "Gemini"
        case .opencodeGo: return "OpenCode"
        }
    }

    var unavailableShortLabel: String {
        switch self {
        case .gpt: return "未登录"
        case .antigravity: return "未运行"
        case .opencodeGo: return "未配置"
        }
    }
}

struct QuotaWindow: Codable, Equatable, Sendable {
    let windowSeconds: Int
    let usedPercent: Int
    let resetAt: Date?

    init(windowSeconds: Int, usedPercent: Int, resetAt: Date? = nil) {
        self.windowSeconds = max(0, windowSeconds)
        self.usedPercent = max(0, min(100, usedPercent))
        self.resetAt = resetAt
    }

    var remainingPercent: Int { max(0, min(100, 100 - usedPercent)) }

    func resetRemainingMinutes(now: Date = Date()) -> Int? {
        guard let resetAt else { return nil }
        let delta = resetAt.timeIntervalSince(now)
        guard delta.isFinite else { return nil }
        if delta <= 0 { return 0 }
        let mins = ceil(delta / 60.0)
        if !mins.isFinite || mins >= Double(Int.max) { return Int.max }
        return Int(mins)
    }

    func resetShortText(now: Date = Date()) -> String {
        guard let mins = resetRemainingMinutes(now: now) else { return "" }
        if mins == 0 { return "<1m 后重置" }
        if mins < 60 { return "\(mins)m 后重置" }
        if mins < 1440 {
            let h = mins / 60
            let m = mins % 60
            return m == 0 ? "\(h)h 后重置" : "\(h)h\(String(format: "%02d", m))m 后重置"
        }
        let d = mins / 1440
        let h = (mins % 1440) / 60
        return h == 0 ? "\(d) 天后重置" : "\(d) 天 \(h)h 后重置"
    }

    func resetDateCompactText(timeZone: TimeZone = .current) -> String {
        guard let resetAt else { return "" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = timeZone
        f.dateFormat = "MM/dd HH:mm"
        return f.string(from: resetAt)
    }

    func resetMonthDayText(timeZone: TimeZone = .current) -> String {
        guard let resetAt else { return "" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = timeZone
        f.dateFormat = "MM/dd"
        return f.string(from: resetAt)
    }

    /// 与设置页 7 天行同款拼法：「MM/dd HH:mm（相对时间）」；无 resetAt 时为空。
    func resetDisplayText(now: Date = Date(), timeZone: TimeZone = .current) -> String {
        let dateStr = resetDateCompactText(timeZone: timeZone)
        let relStr = resetShortText(now: now)
        if !dateStr.isEmpty && !relStr.isEmpty { return "\(dateStr)（\(relStr)）" }
        return dateStr.isEmpty ? relStr : "\(dateStr) 重置"
    }
}

struct QuotaPool: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let displayName: String
    let fiveHour: QuotaWindow?
    let sevenDay: QuotaWindow?
    let thirtyDay: QuotaWindow?

    init(id: String,
         displayName: String,
         fiveHour: QuotaWindow?,
         sevenDay: QuotaWindow?,
         thirtyDay: QuotaWindow? = nil) {
        self.id = id
        self.displayName = displayName
        self.fiveHour = fiveHour
        self.sevenDay = sevenDay
        self.thirtyDay = thirtyDay
    }
}

enum ProviderQuotaStatus: Codable, Equatable, Sendable {
    case ok
    case cached
    case unavailable(String)
    case disabled

    private enum CodingKeys: String, CodingKey { case kind, reason }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try c.decode(String.self, forKey: .kind)
        switch kind {
        case "ok": self = .ok
        case "cached": self = .cached
        case "disabled": self = .disabled
        default: self = .unavailable(try c.decodeIfPresent(String.self, forKey: .reason) ?? "未就绪")
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .ok: try c.encode("ok", forKey: .kind)
        case .cached: try c.encode("cached", forKey: .kind)
        case .disabled: try c.encode("disabled", forKey: .kind)
        case .unavailable(let reason):
            try c.encode("unavailable", forKey: .kind)
            try c.encode(reason, forKey: .reason)
        }
    }

    var bleStatusCode: Int {
        switch self {
        case .ok: return 1
        case .cached: return 2
        case .unavailable, .disabled: return 0
        }
    }

    var isUsable: Bool {
        switch self {
        case .ok, .cached: return true
        case .unavailable, .disabled: return false
        }
    }
}

struct ProviderQuotaSnapshot: Codable, Equatable, Sendable {
    var provider: QuotaProvider
    var status: ProviderQuotaStatus
    var pools: [QuotaPool]
    var planName: String?
    var fetchedAt: Date?
    var source: String
    var lastError: String?

    static func unavailable(_ provider: QuotaProvider, reason: String) -> ProviderQuotaSnapshot {
        ProviderQuotaSnapshot(provider: provider, status: .unavailable(reason),
                              pools: [], planName: nil, fetchedAt: nil, source: "none", lastError: reason)
    }

    static func disabled(_ provider: QuotaProvider) -> ProviderQuotaSnapshot {
        ProviderQuotaSnapshot(provider: provider, status: .disabled,
                              pools: [], planName: nil, fetchedAt: nil, source: "disabled", lastError: nil)
    }

    var sourceDisplayName: String {
        switch source {
        case "app-server": return "Codex CLI"
        case "wham/usage": return "Codex OAuth"
        case "sessions": return "会话缓存"
        case "agy-cli": return "Antigravity CLI"
        case "language_server": return "本地服务"
        case "opencode-web": return "OpenCode 控制台"
        case "opencode-agent": return "本机 opencode"
        case "cache": return "上次缓存"
        default: return "未连接"
        }
    }
}

extension ProviderQuotaSnapshot {
    /// 菜单栏展示的额度窗口：默认取最短窗口（5 小时）；更长窗口一旦耗尽
    /// （剩余 0）就升级展示它，因为那才是真正卡住使用的瓶颈：7 天用完展示
    /// 7 天，30 天用完展示 30 天（以此类推）。同一窗口跨池取剩余最低，
    /// 平局取最早重置；短窗口缺失时向更长窗口回退。
    var displayQuotaWindow: QuotaWindow? {
        guard status.isUsable, !pools.isEmpty else { return nil }
        func tightest(_ windows: [QuotaWindow]) -> QuotaWindow? {
            windows.min { a, b in
                if a.remainingPercent != b.remainingPercent {
                    return a.remainingPercent < b.remainingPercent
                }
                return (a.resetAt ?? .distantFuture) < (b.resetAt ?? .distantFuture)
            }
        }
        let fiveHour = tightest(pools.compactMap(\.fiveHour))
        let sevenDay = tightest(pools.compactMap(\.sevenDay))
        let thirtyDay = tightest(pools.compactMap(\.thirtyDay))
        if let thirtyDay, thirtyDay.remainingPercent == 0 { return thirtyDay }
        if let sevenDay, sevenDay.remainingPercent == 0 { return sevenDay }
        return fiveHour ?? sevenDay ?? thirtyDay
    }
}

struct QuotaMonitorConfig: Codable, Equatable, Sendable {
    static let lowestPoolID = "lowest"
    static let minIntervalSeconds = 60
    static let maxIntervalSeconds = 3600
    static let intervalPresets: [Int] = [60, 180, 300, 600]

    var enabled: Bool = true
    var refreshIntervalSeconds: Int = 180
    var showOnFirmware: Bool = true
    var antigravityFirmwarePool: String = QuotaMonitorConfig.lowestPoolID
    // OpenCode Go 登录 Cookie 不入配置：只存系统钥匙串（见 QuotaCredentials.swift），
    // 旧配置文件里的 opencode_go_cookie 键由加载时的迁移层剥离，不再解码保留。
    var opencodeGoWorkspaceId: String = ""

    enum CodingKeys: String, CodingKey {
        case enabled
        case refreshIntervalSeconds = "refresh_interval_seconds"
        case showOnFirmware = "show_on_firmware"
        case antigravityFirmwarePool = "antigravity_firmware_pool"
        case opencodeGoWorkspaceId = "opencode_go_workspace_id"
    }

    init(enabled: Bool = true,
         refreshIntervalSeconds: Int = 180,
         showOnFirmware: Bool = true,
         antigravityFirmwarePool: String = QuotaMonitorConfig.lowestPoolID,
         opencodeGoWorkspaceId: String = "") {
        self.enabled = enabled
        self.refreshIntervalSeconds = Self.clampInterval(refreshIntervalSeconds)
        self.showOnFirmware = showOnFirmware
        let trimmedPool = antigravityFirmwarePool.trimmingCharacters(in: .whitespacesAndNewlines)
        self.antigravityFirmwarePool = trimmedPool.isEmpty ? Self.lowestPoolID : trimmedPool
        self.opencodeGoWorkspaceId = opencodeGoWorkspaceId.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? true
        let rawInterval = (try? c.decodeIfPresent(Int.self, forKey: .refreshIntervalSeconds)) ?? 180
        refreshIntervalSeconds = Self.clampInterval(rawInterval)
        showOnFirmware = (try? c.decodeIfPresent(Bool.self, forKey: .showOnFirmware)) ?? true
        let rawPool = (try? c.decodeIfPresent(String.self, forKey: .antigravityFirmwarePool)) ?? Self.lowestPoolID
        let trimmedPool = rawPool.trimmingCharacters(in: .whitespacesAndNewlines)
        antigravityFirmwarePool = trimmedPool.isEmpty ? Self.lowestPoolID : trimmedPool
        let rawWS = (try? c.decodeIfPresent(String.self, forKey: .opencodeGoWorkspaceId)) ?? ""
        opencodeGoWorkspaceId = rawWS.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func clampInterval(_ value: Int) -> Int {
        max(minIntervalSeconds, min(maxIntervalSeconds, value))
    }

    func validate() throws {
        guard (Self.minIntervalSeconds...Self.maxIntervalSeconds).contains(refreshIntervalSeconds) else {
            throw SettingsError.invalid("额度刷新间隔须在 60 到 3600 秒之间")
        }
    }
}

enum QuotaSeverity: Equatable {
    case healthy, warning, critical, neutral

    static func forRemaining(_ percent: Int?) -> QuotaSeverity {
        guard let percent else { return .neutral }
        if percent < 20 { return .critical }
        if percent < 50 { return .warning }
        return .healthy
    }

    var color: Color {
        switch self {
        case .healthy: return VoiceTheme.statusGreen
        case .warning: return VoiceTheme.statusAmber
        case .critical: return .red
        case .neutral: return VoiceTheme.secondary
        }
    }
}

struct QuotaFirmwareProviderSummary: Equatable, Sendable {
    let status: Int
    let rem5: Int
    let rem7: Int
    let rem30: Int
    let reset5Min: Int
    let reset7Date: String
    let reset30Date: String
    /// 下拉框整行展示用到期文案：5 小时仅相对时间，7/30 天为绝对+相对，仅内部使用，不进蓝牙载荷。
    let reset5Text: String
    let reset7Text: String
    let reset30Text: String
    let selectedPoolID: String?
    let selectedPoolName: String?

    init(status: Int,
         rem5: Int,
         rem7: Int,
         rem30: Int = -1,
         reset5Min: Int,
         reset7Date: String,
         reset30Date: String = "",
         reset5Text: String = "",
         reset7Text: String = "",
         reset30Text: String = "",
         selectedPoolID: String?,
         selectedPoolName: String?) {
        self.status = status
        self.rem5 = rem5
        self.rem7 = rem7
        self.rem30 = rem30
        self.reset5Min = reset5Min
        self.reset7Date = reset7Date
        self.reset30Date = reset30Date
        self.reset5Text = reset5Text
        self.reset7Text = reset7Text
        self.reset30Text = reset30Text
        self.selectedPoolID = selectedPoolID
        self.selectedPoolName = selectedPoolName
    }

    static let unavailable = QuotaFirmwareProviderSummary(
        status: 0, rem5: -1, rem7: -1, rem30: -1, reset5Min: -1, reset7Date: "", reset30Date: "", selectedPoolID: nil, selectedPoolName: nil)
}

struct QuotaFirmwarePayloads: Equatable, Sendable {
    /// 兼容 1.5.x 固件的单包双厂商载荷（`pc.quota`）。
    let legacy: Data
    /// 面向 1.6.0+ 固件的分条载荷列表（每条 `pc.quota.item` 均 ≤ 95B，永不超 185B MTU）。
    let v2Items: [Data]
}

enum QuotaAggregator {
    static func summarizeSinglePool(_ snapshot: ProviderQuotaSnapshot,
                                    now: Date = Date(),
                                    timeZone: TimeZone = .current) -> QuotaFirmwareProviderSummary {
        guard snapshot.status.isUsable, let pool = snapshot.pools.first else {
            return .unavailable
        }
        let rem5 = pool.fiveHour?.remainingPercent ?? -1
        let rem7 = pool.sevenDay?.remainingPercent ?? -1
        let rem30 = pool.thirtyDay?.remainingPercent ?? -1
        let reset5 = min(300, pool.fiveHour?.resetRemainingMinutes(now: now) ?? -1)
        let reset7 = pool.sevenDay?.resetDateCompactText(timeZone: timeZone) ?? ""
        let reset30 = pool.thirtyDay?.resetDateCompactText(timeZone: timeZone) ?? ""
        return QuotaFirmwareProviderSummary(
            status: snapshot.status.bleStatusCode,
            rem5: rem5,
            rem7: rem7,
            rem30: rem30,
            reset5Min: pool.fiveHour == nil ? -1 : reset5,
            reset7Date: reset7,
            reset30Date: reset30,
            reset5Text: pool.fiveHour?.resetShortText(now: now) ?? "",
            reset7Text: pool.sevenDay?.resetDisplayText(now: now, timeZone: timeZone) ?? "",
            reset30Text: pool.thirtyDay?.resetDisplayText(now: now, timeZone: timeZone) ?? "",
            selectedPoolID: pool.id,
            selectedPoolName: pool.displayName)
    }

    static func summarizeGPT(_ snapshot: ProviderQuotaSnapshot,
                             now: Date = Date(),
                             timeZone: TimeZone = .current) -> QuotaFirmwareProviderSummary {
        summarizeSinglePool(snapshot, now: now, timeZone: timeZone)
    }

    static func summarizeOpenCodeGo(_ snapshot: ProviderQuotaSnapshot,
                                    now: Date = Date(),
                                    timeZone: TimeZone = .current) -> QuotaFirmwareProviderSummary {
        summarizeSinglePool(snapshot, now: now, timeZone: timeZone)
    }

    static func summarizeAntigravity(_ snapshot: ProviderQuotaSnapshot,
                                     preferredPoolID: String,
                                     now: Date = Date(),
                                     timeZone: TimeZone = .current) -> QuotaFirmwareProviderSummary {
        guard snapshot.status.isUsable, !snapshot.pools.isEmpty else {
            return .unavailable
        }
        if preferredPoolID != QuotaMonitorConfig.lowestPoolID,
           let matched = snapshot.pools.first(where: { $0.id == preferredPoolID }) {
            let rem5 = matched.fiveHour?.remainingPercent ?? -1
            let rem7 = matched.sevenDay?.remainingPercent ?? -1
            let reset5 = min(300, matched.fiveHour?.resetRemainingMinutes(now: now) ?? -1)
            let reset7 = matched.sevenDay?.resetDateCompactText(timeZone: timeZone) ?? ""
            return QuotaFirmwareProviderSummary(
                status: snapshot.status.bleStatusCode,
                rem5: rem5,
                rem7: rem7,
                reset5Min: matched.fiveHour == nil ? -1 : reset5,
                reset7Date: reset7,
                reset5Text: matched.fiveHour?.resetShortText(now: now) ?? "",
                reset7Text: matched.sevenDay?.resetDisplayText(now: now, timeZone: timeZone) ?? "",
                selectedPoolID: matched.id,
                selectedPoolName: matched.displayName)
        }
        // 木桶短板：5h 取剩余最低（平局取最早重置），7d 也取剩余最低（平局取最早重置）。
        let poolsWith5h = snapshot.pools.filter { $0.fiveHour != nil }
        let tightest5h = poolsWith5h.min { a, b in
            let ra = a.fiveHour!.remainingPercent
            let rb = b.fiveHour!.remainingPercent
            if ra != rb { return ra < rb }
            let ta = a.fiveHour!.resetAt ?? .distantFuture
            let tb = b.fiveHour!.resetAt ?? .distantFuture
            return ta < tb
        }
        let poolsWith7d = snapshot.pools.filter { $0.sevenDay != nil }
        let tightest7d = poolsWith7d.min { a, b in
            let ra = a.sevenDay!.remainingPercent
            let rb = b.sevenDay!.remainingPercent
            if ra != rb { return ra < rb }
            let ta = a.sevenDay!.resetAt ?? .distantFuture
            let tb = b.sevenDay!.resetAt ?? .distantFuture
            return ta < tb
        }
        let chosen = tightest5h ?? tightest7d ?? snapshot.pools[0]
        let rem5 = tightest5h?.fiveHour?.remainingPercent ?? -1
        let rem7 = tightest7d?.sevenDay?.remainingPercent ?? -1
        let reset5 = min(300, tightest5h?.fiveHour?.resetRemainingMinutes(now: now) ?? -1)
        let reset7 = tightest7d?.sevenDay?.resetDateCompactText(timeZone: timeZone) ?? ""
        return QuotaFirmwareProviderSummary(
            status: snapshot.status.bleStatusCode,
            rem5: rem5,
            rem7: rem7,
            reset5Min: tightest5h?.fiveHour == nil ? -1 : reset5,
            reset7Date: reset7,
            reset5Text: tightest5h?.fiveHour?.resetShortText(now: now) ?? "",
            reset7Text: tightest7d?.sevenDay?.resetDisplayText(now: now, timeZone: timeZone) ?? "",
            selectedPoolID: chosen.id,
            selectedPoolName: chosen.displayName)
    }

    static func encodeBLEPayload(config: QuotaMonitorConfig,
                                 gpt: ProviderQuotaSnapshot,
                                 antigravity: ProviderQuotaSnapshot,
                                 now: Date = Date(),
                                 timeZone: TimeZone = .current) -> Data {
        let show = config.enabled && config.showOnFirmware
        // 错误只在 Mac 设置页提示：两家全不可用时下发 show:false 撤下仪表盘，不在硬件屏常驻错误标签。
        if !show || !(gpt.status.isUsable || antigravity.status.isUsable) {
            return Data("{\"type\":\"pc.quota\",\"show\":false}".utf8)
        }
        let g = summarizeGPT(gpt, now: now, timeZone: timeZone)
        let a = summarizeAntigravity(antigravity, preferredPoolID: config.antigravityFirmwarePool, now: now, timeZone: timeZone)
        let gD7 = g.reset7Date.isEmpty ? "" : ",\"d7\":\"\(g.reset7Date)\""
        let aD7 = a.reset7Date.isEmpty ? "" : ",\"d7\":\"\(a.reset7Date)\""
        let json = "{\"type\":\"pc.quota\",\"show\":true,"
            + "\"g\":{\"st\":\(g.status),\"r5\":\(g.rem5),\"r7\":\(g.rem7),\"t5\":\(g.reset5Min)\(gD7)},"
            + "\"a\":{\"st\":\(a.status),\"r5\":\(a.rem5),\"r7\":\(a.rem7),\"t5\":\(a.reset5Min)\(aD7)}}"
        return Data(json.utf8)
    }

    static func encodeBLEPayloads(config: QuotaMonitorConfig,
                                  gpt: ProviderQuotaSnapshot,
                                  antigravity: ProviderQuotaSnapshot,
                                  opencodeGo: ProviderQuotaSnapshot,
                                  now: Date = Date(),
                                  timeZone: TimeZone = .current) -> QuotaFirmwarePayloads {
        let legacy = encodeBLEPayload(config: config, gpt: gpt, antigravity: antigravity, now: now, timeZone: timeZone)
        let show = config.enabled && config.showOnFirmware
        if !show {
            let hide = Data("{\"type\":\"pc.quota\",\"show\":false}".utf8)
            return QuotaFirmwarePayloads(legacy: legacy, v2Items: [hide])
        }
        let g = summarizeGPT(gpt, now: now, timeZone: timeZone)
        let a = summarizeAntigravity(antigravity, preferredPoolID: config.antigravityFirmwarePool, now: now, timeZone: timeZone)
        let o = summarizeOpenCodeGo(opencodeGo, now: now, timeZone: timeZone)
        // 三家全不可用时撤下仪表盘（show:false），错误细节保留在 Mac 设置页；
        // 部分不可用仍逐项下发（含 st=0 项）：必须显式下发，固件才能清除该槽位旧数据并隐藏整卡。
        guard gpt.status.isUsable || antigravity.status.isUsable || opencodeGo.status.isUsable else {
            let hide = Data("{\"type\":\"pc.quota\",\"show\":false}".utf8)
            return QuotaFirmwarePayloads(legacy: legacy, v2Items: [hide])
        }
        let items: [(Int, QuotaFirmwareProviderSummary)] = [(0, g), (1, a), (2, o)]
        let v2 = items.map { id, s -> Data in
            let r30Field = s.rem30 >= 0 ? ",\"r30\":\(s.rem30)" : ""
            let d7Short = s.reset7Date.isEmpty ? "" : ",\"d7\":\"\(String(s.reset7Date.prefix(5)))\""
            let d30Short = s.reset30Date.isEmpty ? "" : ",\"d30\":\"\(String(s.reset30Date.prefix(5)))\""
            let json = "{\"type\":\"pc.quota.item\",\"id\":\(id),\"show\":true,"
                + "\"st\":\(s.status),\"r5\":\(s.rem5),\"r7\":\(s.rem7)\(r30Field),\"t5\":\(s.reset5Min)\(d7Short)\(d30Short)}"
            return Data(json.utf8)
        }
        return QuotaFirmwarePayloads(legacy: legacy, v2Items: v2)
    }
}

/// 共用的轻量超时子进程执行器与 HTTP 接口协议（供 Codex / Antigravity Probe 注入单测）。
struct QuotaProcessOutput: Sendable {
    let exitCode: Int32
    let stdout: Data
    let stderr: Data
}

protocol QuotaProcessRunning: Sendable {
    func run(executable: String, arguments: [String], stdinData: Data?, timeout: TimeInterval) async throws -> QuotaProcessOutput
}

struct QuotaHTTPResponse: Sendable {
    let statusCode: Int
    let body: Data
}

protocol QuotaHTTPFetching: Sendable {
    func request(url: URL, method: String, headers: [String: String], body: Data?, timeout: TimeInterval, allowLoopbackSelfSigned: Bool) async throws -> QuotaHTTPResponse
}

enum QuotaProbeError: Error, LocalizedError {
    case timeout
    case launchFailed(String)
    case httpStatus(Int)
    case invalidPayload

    var errorDescription: String? {
        switch self {
        case .timeout: return "请求超时"
        case .launchFailed(let msg): return msg
        case .httpStatus(let code): return "HTTP \(code)"
        case .invalidPayload: return "响应格式无法解析"
        }
    }
}

final class SystemProcessRunner: QuotaProcessRunning, @unchecked Sendable {
    private static let maxOutputBytes = 4 * 1024 * 1024

    private final class ProcessState: @unchecked Sendable {
        let lock = NSLock()
        var proc: Process?
        var launched = false
        var finished = false
        var timedOut = false
        var cancelled = false
    }

    private static func readBounded(from handle: FileHandle, limit: Int) -> Data {
        var result = Data()
        while true {
            guard let chunk = try? handle.read(upToCount: 65_536), !chunk.isEmpty else { break }
            if result.count < limit {
                let remaining = limit - result.count
                if chunk.count <= remaining {
                    result.append(chunk)
                } else {
                    result.append(chunk.prefix(remaining))
                }
            }
        }
        try? handle.close()
        return result
    }

    private static func terminateProcess(_ proc: Process) {
        guard proc.isRunning else { return }
        let pid = proc.processIdentifier
        proc.terminate()
        if pid > 0 {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.25) {
                if proc.isRunning {
                    _ = Darwin.kill(pid, SIGKILL)
                }
            }
        }
    }

    func run(executable: String, arguments: [String], stdinData: Data?, timeout: TimeInterval) async throws -> QuotaProcessOutput {
        let state = ProcessState()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                DispatchQueue.global(qos: .utility).async {
                    let resumeOnce: (Result<QuotaProcessOutput, Error>) -> Void = { result in
                        state.lock.lock()
                        guard !state.finished else { state.lock.unlock(); return }
                        state.finished = true
                        state.lock.unlock()
                        cont.resume(with: result)
                    }

                    state.lock.lock()
                    if state.cancelled {
                        state.lock.unlock()
                        resumeOnce(.failure(CancellationError()))
                        return
                    }
                    let proc = Process()
                    proc.executableURL = URL(fileURLWithPath: executable)
                    proc.arguments = arguments
                    let outPipe = Pipe()
                    let errPipe = Pipe()
                    let inPipe: Pipe? = stdinData != nil ? Pipe() : nil
                    proc.standardOutput = outPipe
                    proc.standardError = errPipe
                    proc.standardInput = inPipe ?? FileHandle.nullDevice
                    state.proc = proc
                    state.lock.unlock()

                    let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
                    timer.schedule(deadline: .now() + max(0.5, timeout))
                    timer.setEventHandler {
                        state.lock.lock()
                        state.timedOut = true
                        let launched = state.launched
                        state.lock.unlock()
                        if launched {
                            Self.terminateProcess(proc)
                        }
                        resumeOnce(.failure(QuotaProbeError.timeout))
                    }

                    do {
                        try proc.run()
                        state.lock.lock()
                        state.launched = true
                        let alreadyCancelled = state.cancelled
                        state.lock.unlock()
                        if alreadyCancelled {
                            Self.terminateProcess(proc)
                            resumeOnce(.failure(CancellationError()))
                            return
                        }
                        timer.resume()

                        let ioGroup = DispatchGroup()
                        var outData = Data()
                        var errData = Data()

                        if let stdinData, let inPipe {
                            ioGroup.enter()
                            DispatchQueue.global(qos: .utility).async {
                                defer {
                                    try? inPipe.fileHandleForWriting.close()
                                    ioGroup.leave()
                                }
                                try? inPipe.fileHandleForWriting.write(contentsOf: stdinData)
                            }
                        }

                        ioGroup.enter()
                        DispatchQueue.global(qos: .utility).async {
                            outData = Self.readBounded(from: outPipe.fileHandleForReading, limit: Self.maxOutputBytes)
                            ioGroup.leave()
                        }

                        ioGroup.enter()
                        DispatchQueue.global(qos: .utility).async {
                            errData = Self.readBounded(from: errPipe.fileHandleForReading, limit: Self.maxOutputBytes)
                            ioGroup.leave()
                        }

                        proc.waitUntilExit()
                        ioGroup.wait()
                        timer.cancel()

                        state.lock.lock()
                        let wasTimeout = state.timedOut
                        let wasCancelled = state.cancelled
                        state.lock.unlock()

                        if wasCancelled {
                            resumeOnce(.failure(CancellationError()))
                        } else if wasTimeout {
                            resumeOnce(.failure(QuotaProbeError.timeout))
                        } else {
                            resumeOnce(.success(QuotaProcessOutput(exitCode: proc.terminationStatus, stdout: outData, stderr: errData)))
                        }
                    } catch {
                        timer.cancel()
                        try? outPipe.fileHandleForReading.close()
                        try? errPipe.fileHandleForReading.close()
                        try? inPipe?.fileHandleForWriting.close()
                        resumeOnce(.failure(QuotaProbeError.launchFailed(error.localizedDescription)))
                    }
                }
            }
        } onCancel: {
            state.lock.lock()
            state.cancelled = true
            let proc = state.proc
            let launched = state.launched
            state.lock.unlock()
            if launched, let proc {
                Self.terminateProcess(proc)
            }
        }
    }
}

private final class LoopbackSelfSignedDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let host = challenge.protectionSpace.host
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           host == "127.0.0.1" || host == "localhost" || host == "::1",
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }
        completionHandler(.performDefaultHandling, nil)
    }
}

final class SystemHTTPFetcher: QuotaHTTPFetching, @unchecked Sendable {
    private let loopbackDelegate = LoopbackSelfSignedDelegate()
    private let lock = NSLock()
    private var _standardSession: URLSession?
    private var _loopbackSession: URLSession?

    deinit {
        _standardSession?.finishTasksAndInvalidate()
        _loopbackSession?.finishTasksAndInvalidate()
    }

    private func session(allowLoopbackSelfSigned: Bool, isLoopback: Bool) -> URLSession {
        lock.lock()
        defer { lock.unlock() }
        if allowLoopbackSelfSigned && isLoopback {
            if let existing = _loopbackSession { return existing }
            let cfg = URLSessionConfiguration.ephemeral
            cfg.waitsForConnectivity = false
            let created = URLSession(configuration: cfg, delegate: loopbackDelegate, delegateQueue: nil)
            _loopbackSession = created
            return created
        } else {
            if let existing = _standardSession { return existing }
            let cfg = URLSessionConfiguration.ephemeral
            cfg.waitsForConnectivity = false
            let created = URLSession(configuration: cfg)
            _standardSession = created
            return created
        }
    }

    func request(url: URL, method: String, headers: [String: String], body: Data?,
                 timeout: TimeInterval, allowLoopbackSelfSigned: Bool) async throws -> QuotaHTTPResponse {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.httpMethod = method
        req.httpBody = body
        if headers.keys.contains(where: { $0.caseInsensitiveCompare("Cookie") == .orderedSame }) {
            req.httpShouldHandleCookies = false
        }
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let isLoopback = url.host == "127.0.0.1" || url.host == "localhost" || url.host == "::1"
        let session = session(allowLoopbackSelfSigned: allowLoopbackSelfSigned, isLoopback: isLoopback)
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw QuotaProbeError.invalidPayload
        }
        return QuotaHTTPResponse(statusCode: http.statusCode, body: data)
    }
}
