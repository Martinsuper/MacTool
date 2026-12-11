import Foundation

private struct QuotaCacheFile: Codable {
    var gpt: ProviderQuotaSnapshot?
    var antigravity: ProviderQuotaSnapshot?
    var opencodeGo: ProviderQuotaSnapshot?
}

@MainActor
final class QuotaMonitor: ObservableObject {
    @Published private(set) var config: QuotaMonitorConfig
    @Published private(set) var gpt: ProviderQuotaSnapshot
    @Published private(set) var antigravity: ProviderQuotaSnapshot
    @Published private(set) var opencodeGo: ProviderQuotaSnapshot
    @Published private(set) var isRefreshing = false
    @Published private(set) var lastUpdatedAt: Date?

    var onFirmwarePayloadChanged: ((Data?) -> Void)?
    var onFirmwarePayloadsChanged: ((QuotaFirmwarePayloads?) -> Void)?

    private let codexProbe: CodexQuotaProbing
    private let antigravityProbe: AntigravityQuotaProbing
    private let opencodeGoProbe: OpenCodeGoQuotaProbing
    private let cookieStore: any QuotaCookieStore
    /// 钥匙串 Cookie 的内存缓存：轮询不反复读钥匙串，仅启动/显式保存时刷新。
    private var opencodeGoCookie: String
    private let cacheURL: URL
    private let nowProvider: () -> Date
    private var cache = QuotaCacheFile()
    private var pollTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var lastManualRefreshAt: Date = .distantPast
    private var lastEmittedPayload: Data?
    private var lastEmittedPayloads: QuotaFirmwarePayloads?
    private var hasCompletedInitialProbe = false
    private var activeRefreshCount = 0
    private var refreshGeneration: UInt64 = 0

    deinit {
        pollTask?.cancel()
        refreshTask?.cancel()
    }

    init(config: QuotaMonitorConfig,
         codexProbe: CodexQuotaProbing = CodexQuotaProbe(),
         antigravityProbe: AntigravityQuotaProbing = AntigravityQuotaProbe(),
         opencodeGoProbe: OpenCodeGoQuotaProbing = OpenCodeGoQuotaProbe(),
         cookieStore: any QuotaCookieStore = QuotaKeychainStore(),
         cacheURL: URL = Log.appSupportDir.appendingPathComponent("quota-cache.json"),
         nowProvider: @escaping () -> Date = Date.init) {
        let storedCookie = cookieStore.readCookie()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.config = config
        self.codexProbe = codexProbe
        self.antigravityProbe = antigravityProbe
        self.opencodeGoProbe = opencodeGoProbe
        self.cookieStore = cookieStore
        self.opencodeGoCookie = storedCookie
        self.cacheURL = cacheURL
        self.nowProvider = nowProvider
        self.gpt = config.enabled ? .unavailable(.gpt, reason: "等待首次刷新") : .disabled(.gpt)
        self.antigravity = config.enabled ? .unavailable(.antigravity, reason: "等待首次刷新") : .disabled(.antigravity)
        self.opencodeGo = config.enabled ? .unavailable(.opencodeGo, reason: "等待首次刷新") : .disabled(.opencodeGo)

        loadDiskCache()
        if !config.enabled {
            self.gpt = .disabled(.gpt)
            self.antigravity = .disabled(.antigravity)
            self.opencodeGo = .disabled(.opencodeGo)
        } else {
            if var cachedGPT = cache.gpt {
                cachedGPT.status = .cached
                self.gpt = cachedGPT
            }
            if var cachedAGY = cache.antigravity {
                cachedAGY.status = .cached
                self.antigravity = cachedAGY
            }
            if var cachedOC = cache.opencodeGo {
                cachedOC.status = .cached
                self.opencodeGo = cachedOC
            }
            self.lastUpdatedAt = [cache.gpt?.fetchedAt, cache.antigravity?.fetchedAt, cache.opencodeGo?.fetchedAt].compactMap { $0 }.max()
        }
    }

    var currentFirmwarePayload: Data? {
        currentFirmwarePayloads?.legacy
    }

    var currentFirmwarePayloads: QuotaFirmwarePayloads? {
        if !config.enabled || !config.showOnFirmware {
            return QuotaAggregator.encodeBLEPayloads(config: config, gpt: gpt, antigravity: antigravity, opencodeGo: opencodeGo, now: nowProvider())
        }
        // 冷启动无缓存时等待首次探测完成再发首包，避免硬件屏幕短暂闪现“未登录/未运行”。
        guard hasCompletedInitialProbe || gpt.status.isUsable || antigravity.status.isUsable || opencodeGo.status.isUsable else {
            return nil
        }
        return QuotaAggregator.encodeBLEPayloads(config: config, gpt: gpt, antigravity: antigravity, opencodeGo: opencodeGo, now: nowProvider())
    }

    var firmwareAntigravitySummary: QuotaFirmwareProviderSummary {
        QuotaAggregator.summarizeAntigravity(antigravity, preferredPoolID: config.antigravityFirmwarePool, now: nowProvider())
    }

    var firmwareGPTSummary: QuotaFirmwareProviderSummary {
        QuotaAggregator.summarizeGPT(gpt, now: nowProvider())
    }

    var firmwareOpenCodeGoSummary: QuotaFirmwareProviderSummary {
        QuotaAggregator.summarizeOpenCodeGo(opencodeGo, now: nowProvider())
    }

    func start() {
        emitFirmwarePayloadIfNeeded()
        restartPolling()
    }

    func stop() {
        pollTask?.cancel(); pollTask = nil
        refreshTask?.cancel(); refreshTask = nil
    }

    func apply(_ newConfig: QuotaMonitorConfig) {
        guard newConfig != config else { return }
        let wasEnabled = config.enabled
        let intervalChanged = config.refreshIntervalSeconds != newConfig.refreshIntervalSeconds
        let opencodeCredsChanged = config.opencodeGoWorkspaceId != newConfig.opencodeGoWorkspaceId
        config = newConfig

        if !newConfig.enabled {
            stop()
            gpt = .disabled(.gpt)
            antigravity = .disabled(.antigravity)
            opencodeGo = .disabled(.opencodeGo)
            emitFirmwarePayloadIfNeeded()
            return
        }

        if !wasEnabled {
            if cache.gpt == nil && cache.antigravity == nil && cache.opencodeGo == nil {
                hasCompletedInitialProbe = false
            }
            if var cachedGPT = cache.gpt {
                cachedGPT.status = .cached
                gpt = cachedGPT
            } else {
                gpt = .unavailable(.gpt, reason: "正在刷新")
            }
            if var cachedAGY = cache.antigravity {
                cachedAGY.status = .cached
                antigravity = cachedAGY
            } else {
                antigravity = .unavailable(.antigravity, reason: "正在刷新")
            }
            if var cachedOC = cache.opencodeGo {
                cachedOC.status = .cached
                opencodeGo = cachedOC
            } else {
                opencodeGo = .unavailable(.opencodeGo, reason: "正在刷新")
            }
            emitFirmwarePayloadIfNeeded()
            restartPolling()
        } else {
            if opencodeCredsChanged && opencodeGoCookie.isEmpty {
                cache.opencodeGo = nil
                opencodeGo = .unavailable(.opencodeGo, reason: "正在刷新")
                saveDiskCache()
            }
            emitFirmwarePayloadIfNeeded()
            if intervalChanged {
                restartPolling()
            } else if opencodeCredsChanged {
                refreshNow(force: true)
            }
        }
    }

    // MARK: - Cookie 钥匙串管理（设置页显式保存/清除时调用，写入成功后立即生效）

    var hasStoredCookie: Bool {
        !opencodeGoCookie.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func saveStoredCookie(_ cookie: String) throws {
        try cookieStore.saveCookie(cookie)
        reloadCookieFromStore()
    }

    func deleteStoredCookie() throws {
        try cookieStore.deleteCookie()
        reloadCookieFromStore()
    }

    /// 从钥匙串重读并和内存缓存比对：清空时清额度缓存，变更时强制刷新一次。
    func reloadCookieFromStore() {
        let fresh = cookieStore.readCookie().trimmingCharacters(in: .whitespacesAndNewlines)
        guard fresh != opencodeGoCookie else { return }
        opencodeGoCookie = fresh
        if fresh.isEmpty {
            // Cookie 清空不等于放弃额度：立即刷新一次，本机 opencode 服务路径可直接给出额度；
            // 服务也不可用时探测结果为「未配置 Cookie」，设置页会提示二选一处理方式。
            cache.opencodeGo = nil
            opencodeGo = config.enabled ? .unavailable(.opencodeGo, reason: "正在刷新") : .disabled(.opencodeGo)
            saveDiskCache()
            if config.enabled {
                refreshNow(force: true)
            }
        } else if config.enabled {
            refreshNow(force: true)
        }
        emitFirmwarePayloadIfNeeded()
    }

    func refreshNow(force: Bool = false) {
        guard config.enabled else { return }
        let now = nowProvider()
        if !force && now.timeIntervalSince(lastManualRefreshAt) < 1.0 && isRefreshing {
            return
        }
        lastManualRefreshAt = now
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            await self?.performRefresh()
        }
    }

    func performRefresh() async {
        guard config.enabled else { return }
        refreshGeneration &+= 1
        let generation = refreshGeneration
        activeRefreshCount += 1
        isRefreshing = true
        defer {
            activeRefreshCount = max(0, activeRefreshCount - 1)
            isRefreshing = activeRefreshCount > 0
        }

        let now = nowProvider()
        let ocCookie = opencodeGoCookie
        let ocWorkspace = config.opencodeGoWorkspaceId
        async let gptResult = codexProbe.fetch(now: now)
        async let agyResult = antigravityProbe.fetch(now: now)
        async let ocResult = opencodeGoProbe.fetch(cookie: ocCookie, workspaceId: ocWorkspace, now: now)
        let (freshGPT, freshAGY, freshOC) = await(gptResult, agyResult, ocResult)
        guard !Task.isCancelled, config.enabled, generation == refreshGeneration else { return }

        gpt = reconcile(fresh: freshGPT, cached: &cache.gpt)
        antigravity = reconcile(fresh: freshAGY, cached: &cache.antigravity)
        // OpenCode Go 与其他两家统一走缓存合并：无 Cookie 时仍可经本机 opencode 服务查额度，
        // 服务瞬时不可用时保留上次缓存（设置页会标注缓存与最新失败原因）。
        opencodeGo = reconcile(fresh: freshOC, cached: &cache.opencodeGo)
        hasCompletedInitialProbe = true
        lastUpdatedAt = [gpt.fetchedAt, antigravity.fetchedAt, opencodeGo.fetchedAt].compactMap { $0 }.max() ?? now
        let gSum = firmwareGPTSummary
        let aSum = firmwareAntigravitySummary
        let oSum = firmwareOpenCodeGoSummary
        let ocR30Suffix = oSum.rem30 >= 0 ? ",r30=\(oSum.rem30)" : ""
        let ocErrSuffix = (opencodeGo.lastError?.isEmpty == false) ? ",err=\(opencodeGo.lastError!)" : ""
        Log.line("[quota] 刷新完成 gpt=(\(gpt.source),st=\(gSum.status),r5=\(gSum.rem5),r7=\(gSum.rem7)) agy=(\(antigravity.source),st=\(aSum.status),r5=\(aSum.rem5),r7=\(aSum.rem7),pools=\(antigravity.pools.count)) opencode=(\(opencodeGo.source),st=\(oSum.status),r5=\(oSum.rem5),r7=\(oSum.rem7)\(ocR30Suffix)\(ocErrSuffix))")
        saveDiskCache()
        emitFirmwarePayloadIfNeeded()
    }

    private func restartPolling() {
        pollTask?.cancel()
        guard config.enabled else { return }
        pollTask = Task { [weak self] in
            await self?.performRefresh()
            while !Task.isCancelled {
                guard let seconds = self?.config.refreshIntervalSeconds else { return }
                do {
                    try await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000)
                } catch {
                    return
                }
                guard !Task.isCancelled, let self else { return }
                await self.performRefresh()
            }
        }
    }

    private func reconcile(fresh: ProviderQuotaSnapshot,
                           cached: inout ProviderQuotaSnapshot?) -> ProviderQuotaSnapshot {
        switch fresh.status {
        case .ok:
            cached = fresh
            return fresh
        case .cached:
            // 例如 Codex L3 sessions JSONL：与磁盘缓存比较时间戳，保留更新的一份。
            if let existing = cached,
               let oldAt = existing.fetchedAt,
               let newAt = fresh.fetchedAt,
               oldAt > newAt {
                var kept = existing
                kept.status = .cached
                return kept
            }
            cached = fresh
            return fresh
        case .unavailable(let reason):
            if var existing = cached {
                existing.status = .cached
                existing.source = existing.source == "none" ? "cache" : existing.source
                existing.lastError = reason
                return existing
            }
            return fresh
        case .disabled:
            return fresh
        }
    }

    private func emitFirmwarePayloadIfNeeded() {
        let payloads = currentFirmwarePayloads
        if payloads != lastEmittedPayloads {
            lastEmittedPayloads = payloads
            onFirmwarePayloadsChanged?(payloads)
        }
        let legacy = payloads?.legacy
        if legacy != lastEmittedPayload {
            lastEmittedPayload = legacy
            onFirmwarePayloadChanged?(legacy)
        }
    }

    private func loadDiskCache() {
        guard let data = try? Data(contentsOf: cacheURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let decoded = try? decoder.decode(QuotaCacheFile.self, from: data) {
            cache = decoded
        }
    }

    private func saveDiskCache() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(cache) else { return }
        try? FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? data.write(to: cacheURL, options: .atomic)
    }
}
