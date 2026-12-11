//
// ClipboardPanelController.swift
// MacTool 插件平台 · FeaturePlugins 模块 · BusinessPlugins/ClipboardPanel
//
// 剪贴板面板控制器（T47）：持有 T46 存储（经公开 API 消费）与三组
// 缝隙注入，承担采集、呈现切换、粘贴、归档转发与搜索摘要：
// - 采集：激活且采集开启时订阅变化；新快照先按变更计数去重
//   （计数不变不重复记录），再经 T46 record 入存储（内容去重在
//   存储层按内容键收敛，收藏标记以条目标识为键保留不变）；空格式
//   快照跳过不记录；停用 / 关闭采集取消订阅且存储数据保留不清空；
// - 代次隔离：面板每次显示 / 隐藏、用户关闭与停用均推进代次计数；
//   在途搜索与粘贴在提交前复核代次，过期结果一律丢弃并计数，
//   不重新唤起面板、不写入剪贴板（搜索两阶段、粘贴两阶段）；
// - 收藏标记：面板层以条目标识维护集合（T46 条目本身无收藏字段），
//   仅影响摘要的 isFavorite 展示，不影响粘贴格式集；
// - 记录任务经显式登记队列串行化在途处理，flushPendingRecordings
//   提供确定性屏障（测试手动推送后据此等待，无真实等待轮询）。
//

import Foundation
import PluginSDK

// MARK: - 归档模式

/// 面板命令归档导入模式（线上字面值即 schema 枚举，映射 T46 模式）。
public enum ClipboardPanelArchiveImportMode: String, Codable, Sendable, Hashable, CaseIterable {
    /// 整份替换。
    case replace
    /// 合并（按内容键去重）。
    case merge

    /// 映射到 T46 归档导入模式。
    public var domainMode: ClipboardArchiveImportMode {
        switch self {
        case .replace: return .replace
        case .merge: return .merge
        }
    }

    /// 由 T46 归档导入模式映射。
    public init(domainMode: ClipboardArchiveImportMode) {
        switch domainMode {
        case .replace: self = .replace
        case .merge: self = .merge
        }
    }
}

// MARK: - 摘要与结果值类型

/// 条目摘要：搜索命令的展示投影（不含格式字节正文）。
public struct ClipboardPanelEntrySummary: Codable, Sendable, Equatable {
    /// 条目标识字符串。
    public let entryID: String
    /// 格式种类标识列表（按统一类型标识升序）。
    public let formatIdentifiers: [String]
    /// 全部格式字节总和。
    public let totalByteCount: Int64
    /// 使用计数。
    public let useCount: Int64
    /// 创建时刻（注入时钟毫秒）。
    public let createdAtMilliseconds: Int64
    /// 最近使用时刻（注入时钟毫秒）。
    public let lastUsedAtMilliseconds: Int64
    /// 面板层收藏标记（仅展示，不影响粘贴内容）。
    public let isFavorite: Bool
    /// 文本预览（首个可解码文本格式的前若干字符；无文本格式时为 nil）。
    public let textPreview: String?

    /// 公开构造。
    public init(
        entryID: String,
        formatIdentifiers: [String],
        totalByteCount: Int64,
        useCount: Int64,
        createdAtMilliseconds: Int64,
        lastUsedAtMilliseconds: Int64,
        isFavorite: Bool,
        textPreview: String?
    ) {
        self.entryID = entryID
        self.formatIdentifiers = formatIdentifiers
        self.totalByteCount = totalByteCount
        self.useCount = useCount
        self.createdAtMilliseconds = createdAtMilliseconds
        self.lastUsedAtMilliseconds = lastUsedAtMilliseconds
        self.isFavorite = isFavorite
        self.textPreview = textPreview
    }

    /// 由 T46 条目与收藏标记生成摘要（预览按 Unicode 码点截断，
    /// 与输出 schema 的 maxLength 同口径）。
    static func make(entry: ClipboardEntry, isFavorite: Bool) -> ClipboardPanelEntrySummary {
        let preview = entry.textContents.first.map {
            String(String.UnicodeScalarView(
                $0.unicodeScalars.prefix(
                    ClipboardPanelLimits.maxTextPreviewCharacters
                )
            ))
        }
        return ClipboardPanelEntrySummary(
            entryID: entry.id.rawValue,
            formatIdentifiers: entry.formats.map(\.uniformTypeIdentifier),
            totalByteCount: entry.totalByteCount,
            useCount: entry.useCount,
            createdAtMilliseconds: entry.createdAtMilliseconds,
            lastUsedAtMilliseconds: entry.lastUsedAtMilliseconds,
            isFavorite: isFavorite,
            textPreview: preview
        )
    }
}

/// 呈现切换结果：切换后可见状态与当前代次。
public struct ClipboardPanelToggleState: Sendable, Equatable {
    /// 切换后面板是否可见。
    public let isVisible: Bool
    /// 切换后代次计数（每次显示 / 隐藏各推进一次）。
    public let generation: Int64

    /// 公开构造。
    public init(isVisible: Bool, generation: Int64) {
        self.isVisible = isVisible
        self.generation = generation
    }
}

/// 粘贴结果：已写入条目的格式集摘要与刷新后的使用计数。
public struct ClipboardPanelPasteResult: Sendable, Equatable {
    /// 条目标识。
    public let entryID: ClipboardEntryID
    /// 已写入的格式集（与条目格式集全等，收藏标记不影响）。
    public let formats: [ClipboardFormatData]
    /// 全部格式字节总和。
    public let totalByteCount: Int64
    /// 写入后刷新得到的使用计数。
    public let useCount: Int64

    /// 公开构造。
    public init(
        entryID: ClipboardEntryID,
        formats: [ClipboardFormatData],
        totalByteCount: Int64,
        useCount: Int64
    ) {
        self.entryID = entryID
        self.formats = formats
        self.totalByteCount = totalByteCount
        self.useCount = useCount
    }
}

/// 粘贴准备结果（两阶段提交凭据）：捕获条目格式集与起始代次，
/// 提交时复核代次未切换方可写入剪贴板。
public struct ClipboardPanelPreparedPaste: Sendable, Equatable {
    /// 准备开始时的代次计数。
    public let generation: Int64
    /// 待粘贴条目标识。
    public let entryID: ClipboardEntryID
    /// 待写入的完整格式集（条目格式集原样）。
    public let formats: [ClipboardFormatData]

    /// 公开构造。
    public init(
        generation: Int64,
        entryID: ClipboardEntryID,
        formats: [ClipboardFormatData]
    ) {
        self.generation = generation
        self.entryID = entryID
        self.formats = formats
    }
}

// MARK: - 诊断快照

/// 控制器诊断快照：代次、订阅与归因计数均可观测（无内容正文）。
public struct ClipboardPanelDiagnostics: Sendable, Equatable {
    /// 当前代次计数（显示 / 隐藏 / 用户关闭 / 停用各推进）。
    public let generation: Int64
    /// 面板当前是否可见。
    public let isPanelVisible: Bool
    /// 插件是否处于激活态（停用后为 false）。
    public let isActive: Bool
    /// 采集是否订阅中（激活且采集开启时为 true）。
    public let isCollecting: Bool
    /// 当前活跃订阅数（0 或 1）。
    public let activeSubscriptionCount: Int
    /// 最近接受的变更计数（去重基线）；未订阅时为 nil。
    public let lastSeenChangeCount: Int64?
    /// 已接受写入存储的快照数（含内容去重命中）。
    public let recordedSnapshotCount: Int64
    /// 内容去重命中数（计数新但内容键与既有条目相同）。
    public let duplicateContentSnapshotCount: Int64
    /// 因变更计数不变被过滤的重复快照数。
    public let filteredDuplicateSnapshotCount: Int64
    /// 空格式快照跳过数。
    public let emptySnapshotCount: Int64
    /// 入存储失败数（最近失败类别见 lastFailureKind）。
    public let failedRecordingCount: Int64
    /// 最近一次入存储失败的错误类别字符串（PluginError kind 或 unknown）。
    public let lastFailureKind: String?
    /// 迟到结果丢弃数（代次切换后搜索 / 粘贴 / 采集的过期结果）。
    public let droppedLateResultCount: Int64
    /// 当前收藏条目标识（按标识升序）。
    public let favoriteEntryIDs: [ClipboardEntryID]

    /// 公开构造。
    public init(
        generation: Int64,
        isPanelVisible: Bool,
        isActive: Bool,
        isCollecting: Bool,
        activeSubscriptionCount: Int,
        lastSeenChangeCount: Int64?,
        recordedSnapshotCount: Int64,
        duplicateContentSnapshotCount: Int64,
        filteredDuplicateSnapshotCount: Int64,
        emptySnapshotCount: Int64,
        failedRecordingCount: Int64,
        lastFailureKind: String?,
        droppedLateResultCount: Int64,
        favoriteEntryIDs: [ClipboardEntryID]
    ) {
        self.generation = generation
        self.isPanelVisible = isPanelVisible
        self.isActive = isActive
        self.isCollecting = isCollecting
        self.activeSubscriptionCount = activeSubscriptionCount
        self.lastSeenChangeCount = lastSeenChangeCount
        self.recordedSnapshotCount = recordedSnapshotCount
        self.duplicateContentSnapshotCount = duplicateContentSnapshotCount
        self.filteredDuplicateSnapshotCount = filteredDuplicateSnapshotCount
        self.emptySnapshotCount = emptySnapshotCount
        self.failedRecordingCount = failedRecordingCount
        self.lastFailureKind = lastFailureKind
        self.droppedLateResultCount = droppedLateResultCount
        self.favoriteEntryIDs = favoriteEntryIDs
    }
}

// MARK: - 控制器

/// 剪贴板面板控制器：线程安全，全部状态经内部锁保护；
/// 存储访问经 T46 actor 串行执行，缝隙失败结构化透传。
public final class ClipboardPanelController: @unchecked Sendable {
    /// 注入的 T46 领域存储（经公开 API 消费）。
    public let store: ClipboardDomainStore

    private let observer: any ClipboardPanelObserving
    private let writer: any ClipboardPanelWriting
    private let presenter: any ClipboardPanelPresenting

    private let lock = NSLock()
    private var subscription: ClipboardPanelSubscription?
    private var activeFlag = false
    private var collectingFlag = false
    private var panelVisibleFlag = false
    private var generationValue: Int64 = 0
    private var lastChangeCountValue: Int64?
    private var recordedCount: Int64 = 0
    private var duplicateContentCount: Int64 = 0
    private var filteredDuplicateCount: Int64 = 0
    private var emptySnapshotTotal: Int64 = 0
    private var failedRecordingCountTotal: Int64 = 0
    private var lastFailureKindValue: String?
    private var droppedLateCount: Int64 = 0
    private var favoriteIDs: Set<ClipboardEntryID> = []
    private var pendingRecordings: [Task<Void, Never>] = []

    /// 公开构造：注入存储与三组缝隙；构造时向呈现缝隙登记关闭回调。
    public init(
        store: ClipboardDomainStore,
        observer: any ClipboardPanelObserving,
        writer: any ClipboardPanelWriting,
        presenter: any ClipboardPanelPresenting
    ) {
        self.store = store
        self.observer = observer
        self.writer = writer
        self.presenter = presenter
        presenter.setCloseHandler { [weak self] in
            self?.handlePanelClosedByUser()
        }
    }

    // MARK: - 可观测状态

    /// 诊断快照（代次、订阅与归因计数）。
    public func diagnostics() -> ClipboardPanelDiagnostics {
        lock.lock()
        defer { lock.unlock() }
        return ClipboardPanelDiagnostics(
            generation: generationValue,
            isPanelVisible: panelVisibleFlag,
            isActive: activeFlag,
            isCollecting: collectingFlag,
            activeSubscriptionCount: subscription != nil ? 1 : 0,
            lastSeenChangeCount: lastChangeCountValue,
            recordedSnapshotCount: recordedCount,
            duplicateContentSnapshotCount: duplicateContentCount,
            filteredDuplicateSnapshotCount: filteredDuplicateCount,
            emptySnapshotCount: emptySnapshotTotal,
            failedRecordingCount: failedRecordingCountTotal,
            lastFailureKind: lastFailureKindValue,
            droppedLateResultCount: droppedLateCount,
            favoriteEntryIDs: favoriteIDs.sorted { $0.rawValue < $1.rawValue }
        )
    }

    /// 指定条目是否被标记收藏（面板层集合）。
    public func isFavorite(entryID: ClipboardEntryID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return favoriteIDs.contains(entryID)
    }

    /// 标记 / 取消收藏：条目须存在于存储中（不存在结构化拒绝）；
    /// 收藏标记保存在面板层，记录去重命中时条目标识不变故标记保留。
    public func setFavorite(entryID: ClipboardEntryID, isFavorite: Bool) async throws {
        guard (try await store.entry(id: entryID)) != nil else {
            throw PluginError.invalidState(
                "剪贴板条目不存在：\(entryID.rawValue)",
                details: .object(["entryID": .string(entryID.rawValue)])
            )
        }
        lock.withLock {
            if isFavorite {
                favoriteIDs.insert(entryID)
            } else {
                favoriteIDs.remove(entryID)
            }
        }
    }

    // MARK: - 生命周期与采集

    /// 激活：采集开启时订阅变化（重复激活幂等，不重复订阅）；
    /// 采集关闭时不订阅（已订阅时先停止采集）。订阅失败结构化
    /// 拒绝且控制器回到未激活态，不留下半订阅。
    public func activate(collectionEnabled: Bool) throws {
        lock.lock()
        let alreadyCollecting = collectingFlag
        activeFlag = true
        lock.unlock()

        if collectionEnabled {
            if alreadyCollecting { return }
            lock.lock()
            collectingFlag = true
            lock.unlock()
            let newSubscription: ClipboardPanelSubscription
            do {
                newSubscription = try ClipboardPanelSeamSupport.call(
                    { try observer.subscribeToChanges { [weak self] snapshot in
                        self?.handleSnapshot(snapshot)
                    } },
                    unavailableMessage: "系统剪贴板变化订阅失败"
                )
            } catch {
                lock.lock()
                collectingFlag = false
                activeFlag = false
                lock.unlock()
                throw error
            }
            lock.lock()
            if collectingFlag && activeFlag {
                subscription = newSubscription
                lastChangeCountValue = nil
                lock.unlock()
            } else {
                // 订阅期间已被停用：立即取消刚建立的订阅，不残留。
                collectingFlag = false
                lock.unlock()
                newSubscription.cancel()
            }
        } else if alreadyCollecting {
            stopCollecting()
        }
    }

    /// 停止采集：取消订阅并清零去重基线（幂等）；不改变激活态、
    /// 面板可见性与存储数据，代次不推进。
    public func stopCollecting() {
        lock.lock()
        let current = subscription
        subscription = nil
        collectingFlag = false
        lastChangeCountValue = nil
        lock.unlock()
        current?.cancel()
    }

    /// 停用：取消订阅（观察停止）、隐藏面板并推进代次使在途结果
    /// 失效，等待在途记录任务收敛（过期记录只丢弃不写入）；
    /// 存储数据与收藏标记保留不清空。重复停用幂等无副作用。
    public func deactivate() async {
        let (current, wasVisible) = lock.withLock { () -> (ClipboardPanelSubscription?, Bool) in
            let current = subscription
            let wasVisible = panelVisibleFlag
            let wasActive = activeFlag
            subscription = nil
            collectingFlag = false
            activeFlag = false
            panelVisibleFlag = false
            lastChangeCountValue = nil
            if wasActive || current != nil || wasVisible {
                generationValue += 1
            }
            return (current, wasVisible)
        }

        current?.cancel()
        if wasVisible {
            // 停用时的面板隐藏为尽力而为：呈现失败不阻断停用收敛。
            try? presenter.dismissPanel()
        }
        await flushPendingRecordings()
    }

    /// 等待全部在途记录任务收敛（确定性屏障，供测试手动推送后调用）。
    public func flushPendingRecordings() async {
        while true {
            let tasks = lock.withLock { () -> [Task<Void, Never>] in
                let tasks = pendingRecordings
                pendingRecordings.removeAll()
                return tasks
            }
            if tasks.isEmpty { return }
            for task in tasks {
                await task.value
            }
        }
    }

    /// 用户关闭面板的外部事件入口（经呈现缝隙关闭回调触发）：
    /// 隐藏标记并推进代次，在途查询 / 粘贴结果随后一律丢弃。
    public func handlePanelClosedByUser() {
        lock.lock()
        panelVisibleFlag = false
        generationValue += 1
        lock.unlock()
    }

    // MARK: - 面板呈现切换

    /// 切换面板显示 / 隐藏并回当前状态与代次；呈现失败时状态与
    /// 代次不变（结构化错误透传，不推进代次）。
    public func togglePanel() throws -> ClipboardPanelToggleState {
        lock.lock()
        let visible = panelVisibleFlag
        lock.unlock()

        if visible {
            try ClipboardPanelSeamSupport.call(
                { try presenter.dismissPanel() },
                unavailableMessage: "剪贴板面板隐藏失败"
            )
        } else {
            try ClipboardPanelSeamSupport.call(
                { try presenter.presentPanel() },
                unavailableMessage: "剪贴板面板显示失败"
            )
        }

        lock.lock()
        panelVisibleFlag = !visible
        generationValue += 1
        let state = ClipboardPanelToggleState(
            isVisible: panelVisibleFlag, generation: generationValue
        )
        lock.unlock()
        return state
    }

    // MARK: - 搜索（两阶段）

    /// 搜索一阶段：捕获当前代次（供在途结果提交复核）。
    public func beginSearch() -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        return generationValue
    }

    /// 搜索二阶段：执行 T46 文本搜索后复核代次，过期结果丢弃
    /// （计数并抛 staleGeneration），不回任何摘要。
    public func finishSearch(
        generation: Int64,
        query: String,
        limit: Int,
        operationID: OperationID? = nil
    ) async throws -> [ClipboardPanelEntrySummary] {
        let entries = try await store.search(text: query)
        try ensureCurrentGeneration(generation, operationID: operationID)
        let favorites = lock.withLock { favoriteIDs }
        let summaries = entries.map {
            ClipboardPanelEntrySummary.make(
                entry: $0, isFavorite: favorites.contains($0.id)
            )
        }
        guard limit >= 0 else { return [] }
        return Array(summaries.prefix(limit))
    }

    /// 一步搜索：捕获代次并执行 finishSearch（处理器热路径）。
    public func search(
        query: String, limit: Int, operationID: OperationID? = nil
    ) async throws -> [ClipboardPanelEntrySummary] {
        try await finishSearch(
            generation: beginSearch(), query: query, limit: limit,
            operationID: operationID
        )
    }

    // MARK: - 粘贴（两阶段）

    /// 粘贴一阶段：按条目标识取条目格式集并复核代次；
    /// 条目不存在结构化拒绝（不触达写入缝隙）。
    public func preparePaste(
        entryID: ClipboardEntryID, operationID: OperationID? = nil
    ) async throws -> ClipboardPanelPreparedPaste {
        let generation = lock.withLock { generationValue }
        guard let entry = try await store.entry(id: entryID) else {
            throw PluginError.invalidState(
                "剪贴板条目不存在：\(entryID.rawValue)",
                operationID: operationID,
                details: .object(["entryID": .string(entryID.rawValue)])
            )
        }
        try ensureCurrentGeneration(generation, operationID: operationID)
        return ClipboardPanelPreparedPaste(
            generation: generation, entryID: entry.id, formats: entry.formats
        )
    }

    /// 粘贴二阶段：复核代次后经写入缝隙整表写入，再向存储记一次
    /// 使用（刷新最近使用与计数）。代次过期时丢弃且不触达写入缝隙；
    /// 写入已提交后记使用失败时错误透传（副作用已发生，不假装未写）。
    public func commitPaste(
        _ prepared: ClipboardPanelPreparedPaste, operationID: OperationID? = nil
    ) async throws -> ClipboardPanelPasteResult {
        try ensureCurrentGeneration(prepared.generation, operationID: operationID)
        try ClipboardPanelSeamSupport.call(
            { try writer.writeFormats(prepared.formats) },
            unavailableMessage: "系统剪贴板写入失败"
        )
        let updated = try await store.recordUse(entryID: prepared.entryID)
        return ClipboardPanelPasteResult(
            entryID: prepared.entryID,
            formats: prepared.formats,
            totalByteCount: updated.totalByteCount,
            useCount: updated.useCount
        )
    }

    /// 一步粘贴：prepare + commit（处理器热路径）。
    public func pasteEntry(
        entryID: ClipboardEntryID, operationID: OperationID? = nil
    ) async throws -> ClipboardPanelPasteResult {
        let prepared = try await preparePaste(entryID: entryID, operationID: operationID)
        return try await commitPaste(prepared, operationID: operationID)
    }

    // MARK: - 归档转发

    /// 导出归档字节（经 T46 归档 API，确定性排序编码）。
    public func exportArchive() async throws -> Data {
        try await store.exportArchive()
    }

    /// 按显式模式导入归档字节（经 T46 归档 API；摘要 / 版本不符
    /// 由存储层结构化拒绝且现状不变）。
    public func importArchive(
        _ data: Data, mode: ClipboardPanelArchiveImportMode
    ) async throws -> ClipboardArchiveImportResult {
        try await store.importArchive(data, mode: mode.domainMode)
    }

    // MARK: - 内部实现

    /// 变化快照同步入口（订阅回调）：未采集 / 未激活的迟到投递丢弃
    /// 计数；变更计数与去重基线相同只计过滤；空格式跳过；其余先
    /// 更新基线再登记在途记录任务（重复计数在任务完成前同被过滤）。
    private func handleSnapshot(_ snapshot: ClipboardPanelSnapshot) {
        lock.lock()
        guard activeFlag && collectingFlag else {
            droppedLateCount += 1
            lock.unlock()
            return
        }
        if snapshot.changeCount == lastChangeCountValue {
            filteredDuplicateCount += 1
            lock.unlock()
            return
        }
        lastChangeCountValue = snapshot.changeCount
        if snapshot.formats.isEmpty {
            emptySnapshotTotal += 1
            lock.unlock()
            return
        }
        let generation = generationValue
        let task = Task { [weak self] in
            guard let self else { return }
            await self.recordSnapshot(snapshot, generation: generation)
        }
        pendingRecordings.append(task)
        lock.unlock()
    }

    /// 在途记录执行：提交前复核代次与采集态，过期只丢弃不写入；
    /// 入存储失败计数可观测（不重试，真实后端变化会再次投递）。
    private func recordSnapshot(
        _ snapshot: ClipboardPanelSnapshot, generation: Int64
    ) async {
        let valid = lock.withLock { () -> Bool in
            let valid = generationValue == generation && activeFlag && collectingFlag
            if !valid {
                droppedLateCount += 1
            }
            return valid
        }
        guard valid else { return }

        do {
            let result = try await store.record(formats: snapshot.formats)
            lock.withLock {
                recordedCount += 1
                if !result.isNewEntry {
                    duplicateContentCount += 1
                }
            }
        } catch {
            let failureKind = (error as? PluginError)?.kind?.rawValue ?? "unknown"
            lock.withLock {
                failedRecordingCountTotal += 1
                lastFailureKindValue = failureKind
            }
        }
    }

    /// 代次复核：代次已推进或控制器已停用时计一次迟到丢弃并抛
    /// staleGeneration（不唤起面板、不产生任何后续副作用）。
    private func ensureCurrentGeneration(
        _ generation: Int64, operationID: OperationID?
    ) throws {
        lock.lock()
        let current = generationValue
        let active = activeFlag
        lock.unlock()
        guard current == generation && active else {
            lock.lock()
            droppedLateCount += 1
            lock.unlock()
            throw PluginError.staleGeneration(
                "面板结果已过期（代次切换或插件停用），丢弃迟到结果",
                operationID: operationID,
                details: .object([
                    "capturedGeneration": .number(.int(generation)),
                    "currentGeneration": .number(.int(current))
                ])
            )
        }
    }
}
