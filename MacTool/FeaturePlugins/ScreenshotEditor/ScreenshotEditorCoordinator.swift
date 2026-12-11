//
// ScreenshotEditorCoordinator.swift
// MacTool 插件平台 · FeaturePlugins 模块 · ScreenshotEditor
//
// 截图编辑会话协调器（T49-01~04，docs/plugin-implementation-tasks.md T49）：
// - 状态机：idle → editing → exporting → closed（导出失败回 editing，
//   显式关闭与导出成功收敛 closed）；非法转移一律结构化拒绝
//   （invalidState），版本不匹配以 revisionConflict 拒绝（乐观并发）；
// - 命令面：开始会话（T48 帧装配）、添加/移动/删除标注、设置裁剪与缩放，
//   每次可编辑变更经版本单调递增并入撤销栈（重做随新变更清空）；
//   撤销/重做对空栈结构化拒绝（冻结口径），栈深上限可注入；
// - 后台导入：经注入源异步取帧，导入中旧会话保持可用（actor 重入），
//   在途字节计入额度峰值、取消即时回收；预览经注入缝隙生成并计额度；
// - 导出：经注入编解码器以纯值描述编码，经 T23 资源面写为密封资源并
//   回传租约；会话关闭不影响租约存活（结果作用域交接先于释放）；
// - 本文件仅导入 Foundation 与 PluginSDK，绝不使用真实睡眠或轮询。
//

import Foundation
import PluginSDK

// MARK: - 导入进度盒（节流与计数）

/// 导入进度盒：线程安全地累计字节、计数收发次数并按节流环转发。
/// 单次导入独占一个盒，存入会话状态以便实时额度查询读到在途字节。
final class ScreenshotEditorImportProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private let throttleBytes: Int64
    private let handler: ScreenshotEditorImportProgressHandler

    private var receivedCountStorage = 0
    private var forwardedCountStorage = 0
    private var currentBytesStorage: Int64 = 0
    private var maxBytesStorage: Int64 = 0
    private var lastForwardedBytes: Int64 = -1

    init(throttleBytes: Int64, handler: @escaping ScreenshotEditorImportProgressHandler) {
        self.throttleBytes = throttleBytes
        self.handler = handler
    }

    /// 报告一次进度：先在锁内更新计数与转发判定，再在锁外转发，
    /// 避免调用方回调进入协调器时与盒锁形成反序。
    func report(_ progress: ScreenshotEditorImportProgress) {
        lock.lock()
        receivedCountStorage += 1
        currentBytesStorage = max(currentBytesStorage, progress.bytesReceived)
        maxBytesStorage = max(maxBytesStorage, currentBytesStorage)
        let shouldForward = lastForwardedBytes < 0
            || progress.bytesReceived - lastForwardedBytes >= throttleBytes
        if shouldForward {
            lastForwardedBytes = progress.bytesReceived
            forwardedCountStorage += 1
        }
        lock.unlock()
        if shouldForward {
            handler(progress)
        }
    }

    /// 实际收到（导入源发出）的进度次数。
    var receivedCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return receivedCountStorage
    }

    /// 经节流环转发给调用方的进度次数。
    var forwardedCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return forwardedCountStorage
    }

    /// 当前累计接收字节（在途额度口径）。
    var currentBytes: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return currentBytesStorage
    }

    /// 峰值累计接收字节（额度上限校验口径）。
    var maxBytes: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return maxBytesStorage
    }
}

// MARK: - 会话协调器

/// 截图编辑会话协调器：统一编辑模型、撤销重做、后台导入、预览与原图导出。
/// 全部会话状态由 actor 串行保护；缝隙等待期间 actor 可重入，因此导入/
/// 导出在途时旧会话的编辑与查询保持可用（提交时复核状态与版本）。
public actor ScreenshotEditorCoordinator {
    /// 导入源缝隙（未装配时导入以 dependencyUnavailable 拒绝）。
    private let importSource: (any ScreenshotEditorImportSource)?
    /// 缩略图生成缝隙（未装配时预览以 dependencyUnavailable 拒绝）。
    let thumbnailGenerator: (any ScreenshotEditorThumbnailGenerating)?
    /// 编解码缝隙（未装配时导出以 dependencyUnavailable 拒绝）。
    let codec: (any ScreenshotEditorCodec)?
    /// 资源引擎（T23 资源面；与归属插件同时装配才可导出）。
    let resourceEngine: (any ResourceExportEngine)?
    /// 资源归属插件（导出资源记账归属）。
    let ownerPluginID: PluginID?
    /// 额度策略（会话字节总量 / 预览 / 栈深 / 进度节流环）。
    public let limits: ScreenshotEditorLimits

    private let clock: any OperationClock

    /// 可编辑内容（撤销重做的入栈单位，不含预览与版本）。
    struct EditableState: Sendable {
        var sourceFrame: ScreenshotFrameDescriptor?
        var elements: [ScreenshotEditorElement] = []
        var crop: ScreenshotEditorNormalizedRect?
        var zoomScale: Double = 1

        /// 当前视口（裁剪或全幅）。
        var viewportRect: ScreenshotEditorNormalizedRect { crop ?? .full }
    }

    /// 会话运行期状态（actor 隔离；对外只暴露值类型记录快照）。
    struct SessionState {
        let sessionID: SessionID
        let createdAtMilliseconds: Int64
        var status: ScreenshotEditorSessionStatus
        var version: Int64
        var editable: EditableState
        var preview: ScreenshotEditorPreviewInfo?
        var undoStack: [EditableState]
        var redoStack: [EditableState]
        /// 进行中导入的进度盒（无导入时为空；存活期间实时计入在途额度）。
        var activeImportBox: ScreenshotEditorImportProgressBox?
    }

    var sessions: [SessionID: SessionState] = [:]
    private var issuedSessionIDs: Set<String> = []

    /// 公开构造：注入时钟与可选缝隙组；缝隙缺省为 nil（对应能力诚实拒绝，
    /// 真实像素编解码器不在内核装配，由 App 接线层注入）。
    public init(
        clock: any OperationClock,
        importSource: (any ScreenshotEditorImportSource)? = nil,
        thumbnailGenerator: (any ScreenshotEditorThumbnailGenerating)? = nil,
        codec: (any ScreenshotEditorCodec)? = nil,
        resourceEngine: (any ResourceExportEngine)? = nil,
        ownerPluginID: PluginID? = nil,
        limits: ScreenshotEditorLimits = .defaults
    ) {
        self.clock = clock
        self.importSource = importSource
        self.thumbnailGenerator = thumbnailGenerator
        self.codec = codec
        self.resourceEngine = resourceEngine
        self.ownerPluginID = ownerPluginID
        self.limits = limits
    }

    // MARK: - 诊断与查询

    /// 活跃（非关闭终态）会话数量。
    public var activeSessionCount: Int {
        sessions.values.filter { !$0.status.isTerminal }.count
    }

    /// 查询会话记录（已提交字节口径）；未知会话结构化拒绝。
    public func sessionRecord(_ sessionID: SessionID) throws -> ScreenshotEditorSessionRecord {
        guard let state = sessions[sessionID] else {
            throw unknownSessionError(sessionID)
        }
        return makeRecord(state)
    }

    /// 实时内存字节量：已提交字节 + 进行中导入在途字节（取消后即时回落）。
    public func memoryUsageBytes(sessionID: SessionID) throws -> Int64 {
        guard let state = sessions[sessionID] else {
            throw unknownSessionError(sessionID)
        }
        return committedUsageBytes(editable: state.editable, preview: state.preview)
            + (state.activeImportBox?.currentBytes ?? 0)
    }

    // MARK: - 开始会话（T49-01）

    /// 创建空闲编辑会话（版本 0）；装配源帧须再经开始编辑转入 editing。
    public func createSession() -> ScreenshotEditorSessionRecord {
        let sessionID = mintSessionID()
        let state = SessionState(
            sessionID: sessionID,
            createdAtMilliseconds: clock.nowMilliseconds,
            status: .idle,
            version: 0,
            editable: EditableState(),
            preview: nil,
            undoStack: [],
            redoStack: [],
            activeImportBox: nil)
        sessions[sessionID] = state
        return makeRecord(state)
    }

    /// 一步开始编辑：建会（idle）后立即装配 T48 帧进入 editing（版本 1）。
    public func startSession(frame: ScreenshotFrameDescriptor) throws -> ScreenshotEditorSessionRecord {
        let created = createSession()
        return try beginEditing(
            sessionID: created.sessionID, expectedVersion: 0, frame: frame)
    }

    /// 开始编辑：仅 idle 会话可装配源帧；帧结构与字节额度在交付前复核
    /// （字节超过会话上限以 quotaExceeded 拒绝）。
    public func beginEditing(
        sessionID: SessionID,
        expectedVersion: Int64,
        frame: ScreenshotFrameDescriptor
    ) throws -> ScreenshotEditorSessionRecord {
        guard var state = sessions[sessionID] else {
            throw unknownSessionError(sessionID)
        }
        guard state.status == .idle else {
            throw PluginError.invalidState(
                "仅空闲会话可开始编辑（当前状态 \(state.status.rawValue)）")
        }
        try ensureVersion(state, expectedVersion: expectedVersion)
        state.editable.sourceFrame = try validatedSourceFrame(frame)
        state.status = .editing
        state.version += 1
        sessions[sessionID] = state
        return makeRecord(state)
    }

    // MARK: - 标注命令（T49-01）

    /// 添加标注：标识在会话内须唯一；额度在提交前按新清单复核。
    @discardableResult
    public func addElement(
        sessionID: SessionID,
        expectedVersion: Int64,
        element: ScreenshotEditorElement
    ) throws -> ScreenshotEditorSessionRecord {
        let state = try editingState(sessionID: sessionID, expectedVersion: expectedVersion)
        guard !state.editable.elements.contains(where: { $0.id == element.id }) else {
            throw PluginError.invalidState(
                "标注元素标识已存在：\(element.id.rawValue)")
        }
        var candidate = state.editable
        candidate.elements.append(element)
        return try commitMutation(sessionID: sessionID, state: state, candidate: candidate)
    }

    /// 移动标注：按归一化增量平移；平移后坐标须仍在单位范围内。
    @discardableResult
    public func moveElement(
        sessionID: SessionID,
        expectedVersion: Int64,
        elementID: ScreenshotEditorElementID,
        translation: ScreenshotEditorNormalizedDelta
    ) throws -> ScreenshotEditorSessionRecord {
        let state = try editingState(sessionID: sessionID, expectedVersion: expectedVersion)
        guard let index = state.editable.elements.firstIndex(where: { $0.id == elementID }) else {
            throw PluginError.invalidState("未知标注元素：\(elementID.rawValue)")
        }
        var candidate = state.editable
        candidate.elements[index] = try state.editable.elements[index].moved(by: translation)
        return try commitMutation(sessionID: sessionID, state: state, candidate: candidate)
    }

    /// 删除标注（隐藏元素同样可删；删除后序列化不再包含）。
    @discardableResult
    public func removeElement(
        sessionID: SessionID,
        expectedVersion: Int64,
        elementID: ScreenshotEditorElementID
    ) throws -> ScreenshotEditorSessionRecord {
        let state = try editingState(sessionID: sessionID, expectedVersion: expectedVersion)
        guard state.editable.elements.contains(where: { $0.id == elementID }) else {
            throw PluginError.invalidState("未知标注元素：\(elementID.rawValue)")
        }
        var candidate = state.editable
        candidate.elements.removeAll { $0.id == elementID }
        return try commitMutation(sessionID: sessionID, state: state, candidate: candidate)
    }

    // MARK: - 裁剪与缩放（T49-01 / T49-02）

    /// 设置裁剪区域（视口收窄；元素坐标不被改写，仅投影口径变化）。
    @discardableResult
    public func setCrop(
        sessionID: SessionID,
        expectedVersion: Int64,
        crop: ScreenshotEditorNormalizedRect
    ) throws -> ScreenshotEditorSessionRecord {
        let state = try editingState(sessionID: sessionID, expectedVersion: expectedVersion)
        var candidate = state.editable
        candidate.crop = crop
        return try commitMutation(sessionID: sessionID, state: state, candidate: candidate)
    }

    /// 清除裁剪（视口恢复全幅）；无裁剪时仍记一次变更（冻结口径）。
    @discardableResult
    public func clearCrop(
        sessionID: SessionID,
        expectedVersion: Int64
    ) throws -> ScreenshotEditorSessionRecord {
        let state = try editingState(sessionID: sessionID, expectedVersion: expectedVersion)
        var candidate = state.editable
        candidate.crop = nil
        return try commitMutation(sessionID: sessionID, state: state, candidate: candidate)
    }

    /// 设置画布缩放倍率（有限且在 0.1...8.0）。
    @discardableResult
    public func setZoomScale(
        sessionID: SessionID,
        expectedVersion: Int64,
        scale: Double
    ) throws -> ScreenshotEditorSessionRecord {
        guard scale.isFinite, ScreenshotEditorSessionSnapshot.zoomRange.contains(scale) else {
            throw PluginError.invalidState("缩放倍率非法（须有限且在 0.1...8.0）")
        }
        let state = try editingState(sessionID: sessionID, expectedVersion: expectedVersion)
        var candidate = state.editable
        candidate.zoomScale = scale
        return try commitMutation(sessionID: sessionID, state: state, candidate: candidate)
    }

    // MARK: - 撤销与重做（T49-02）

    /// 撤销：恢复上一可编辑状态并入栈重做；空栈结构化拒绝（冻结口径，
    /// 版本不变）。源帧变化时预览一并失效（预览不入历史栈）。
    @discardableResult
    public func undo(
        sessionID: SessionID,
        expectedVersion: Int64
    ) throws -> ScreenshotEditorSessionRecord {
        try applyHistory(sessionID: sessionID, expectedVersion: expectedVersion, undoing: true)
    }

    /// 重做：与撤销对称；空栈结构化拒绝（冻结口径，版本不变）。
    @discardableResult
    public func redo(
        sessionID: SessionID,
        expectedVersion: Int64
    ) throws -> ScreenshotEditorSessionRecord {
        try applyHistory(sessionID: sessionID, expectedVersion: expectedVersion, undoing: false)
    }

    // MARK: - 快照与恢复（T49-02）

    /// 导出会话快照（元素 + 裁剪 + 版本 + 缩放 + 源帧头）；
    /// 空闲会话无源帧可快照，结构化拒绝。
    public func snapshot(
        sessionID: SessionID
    ) throws -> ScreenshotEditorSessionSnapshot {
        guard let state = sessions[sessionID] else {
            throw unknownSessionError(sessionID)
        }
        guard let frame = state.editable.sourceFrame else {
            throw PluginError.invalidState("会话尚未装配源帧，无可快照内容")
        }
        return try ScreenshotEditorSessionSnapshot(
            formatVersion: ScreenshotEditorSessionSnapshot.currentFormatVersion,
            editorSessionID: sessionID,
            sessionVersion: state.version,
            sourceFrame: ScreenshotEditorFrameHeader(descriptor: frame),
            elements: state.editable.elements,
            crop: state.editable.crop,
            zoomScale: state.editable.zoomScale,
            createdAtMilliseconds: state.createdAtMilliseconds)
    }

    /// 恢复快照为新编辑会话（新标识、空历史栈、版本沿用快照版本）；
    /// 格式版本不符拒绝（invalidState），期望版本与快照版本不一致拒绝
    /// （revisionConflict），额度不足拒绝（quotaExceeded）。
    @discardableResult
    public func restoreSnapshot(
        _ snapshot: ScreenshotEditorSessionSnapshot,
        expectedVersion: Int64
    ) throws -> ScreenshotEditorSessionRecord {
        guard snapshot.formatVersion == ScreenshotEditorSessionSnapshot.currentFormatVersion else {
            throw PluginError.invalidState(
                "快照格式版本不匹配：\(snapshot.formatVersion)")
        }
        guard snapshot.sessionVersion == expectedVersion else {
            throw revisionConflictError(
                expected: expectedVersion, actual: snapshot.sessionVersion)
        }
        let frame = try validatedSourceFrame(snapshot.sourceFrame.descriptor)
        guard Set(snapshot.elements.map(\.id)).count == snapshot.elements.count else {
            throw PluginError.invalidState("快照内标注元素标识重复")
        }
        let usage = frame.byteCount + serializedElementsBytes(snapshot.elements)
        guard usage <= limits.maxSessionBytes else {
            throw PluginError.quotaExceeded(
                "恢复快照字节 \(usage) 超过会话上限 \(limits.maxSessionBytes)")
        }
        let sessionID = mintSessionID()
        var editable = EditableState()
        editable.sourceFrame = frame
        editable.elements = snapshot.elements
        editable.crop = snapshot.crop
        editable.zoomScale = snapshot.zoomScale
        let state = SessionState(
            sessionID: sessionID,
            createdAtMilliseconds: clock.nowMilliseconds,
            status: .editing,
            version: snapshot.sessionVersion,
            editable: editable,
            preview: nil,
            undoStack: [],
            redoStack: [],
            activeImportBox: nil)
        sessions[sessionID] = state
        return makeRecord(state)
    }

    // MARK: - 后台导入（T49-03）

    /// 后台导入并替换源帧：经注入源异步取入，旧会话在取入期间保持可用；
    /// 预计字节出现时先行额度预检（源未被触达）；提交时复核结构、
    /// 字节口径、在途峰值与最终总量额度。成功替换源帧并记入撤销栈，
    /// 旧预览随之失效；失败 / 取消不改动当前会话且在途字节即时回收。
    public func importFrame(
        sessionID: SessionID,
        expectedVersion: Int64,
        request: ScreenshotEditorImportRequest,
        progress: @escaping ScreenshotEditorImportProgressHandler = { _ in }
    ) async throws -> ScreenshotEditorImportOutcome {
        var state = try editingState(sessionID: sessionID, expectedVersion: expectedVersion)
        guard state.activeImportBox == nil else {
            throw PluginError.invalidState("已有后台导入进行中，拒绝并发导入")
        }
        guard let source = importSource else {
            throw PluginError.dependencyUnavailable("未装配截图导入源缝隙")
        }
        if let expected = request.expectedByteCount {
            let base = committedUsageBytes(editable: state.editable, preview: state.preview)
            guard base + expected <= limits.maxSessionBytes else {
                throw PluginError.quotaExceeded(
                    "导入预计字节 \(expected) 使会话总量超过上限 "
                        + "\(limits.maxSessionBytes)（当前 \(base)）")
            }
        }
        let box = ScreenshotEditorImportProgressBox(
            throttleBytes: limits.importProgressThrottleBytes, handler: progress)
        state.activeImportBox = box
        sessions[sessionID] = state

        let imported: ScreenshotEditorImportedFrame
        do {
            imported = try await source.importFrame(request) { box.report($0) }
        } catch is CancellationError {
            clearImportBox(sessionID: sessionID, box: box)
            throw PluginError.cancelled("截图后台导入已取消")
        } catch {
            clearImportBox(sessionID: sessionID, box: box)
            throw wrapSeamError(error, context: "截图后台导入失败")
        }
        if Task.isCancelled {
            clearImportBox(sessionID: sessionID, box: box)
            throw PluginError.cancelled("截图后台导入已取消")
        }

        // 同步提交段：会话在取入期间可能被编辑/关闭/导出，须复核归属与状态。
        guard var current = sessions[sessionID] else {
            throw unknownSessionError(sessionID)
        }
        guard current.activeImportBox === box else {
            throw PluginError.invalidState("截图导入已被终结或替代，迟到结果已丢弃")
        }
        guard current.status == .editing else {
            current.activeImportBox = nil
            sessions[sessionID] = current
            throw PluginError.invalidState(
                "会话状态已变更（\(current.status.rawValue)），导入结果已丢弃")
        }
        let descriptor: ScreenshotFrameDescriptor
        do {
            descriptor = try validatedImportedFrame(imported)
            let nonSourceBytes = serializedElementsBytes(current.editable.elements)
                + (current.preview?.byteCount ?? 0)
            guard descriptor.byteCount <= limits.maxSessionBytes - nonSourceBytes else {
                throw PluginError.quotaExceeded(
                    "导入帧字节 \(descriptor.byteCount) 使会话总量超过上限 "
                        + "\(limits.maxSessionBytes)")
            }
            guard box.maxBytes <= limits.maxSessionBytes - nonSourceBytes else {
                throw PluginError.quotaExceeded(
                    "导入在途峰值字节 \(box.maxBytes) 使会话总量超过上限 "
                        + "\(limits.maxSessionBytes)")
            }
        } catch {
            clearImportBox(sessionID: sessionID, box: box)
            throw error
        }

        let previousEditable = current.editable
        recordHistory(&current, previous: previousEditable)
        current.editable.sourceFrame = descriptor
        current.preview = nil
        current.activeImportBox = nil
        current.version += 1
        sessions[sessionID] = current
        return ScreenshotEditorImportOutcome(
            session: makeRecord(current),
            receivedProgressCount: box.receivedCount,
            forwardedProgressCount: box.forwardedCount,
            importedByteCount: descriptor.byteCount)
    }

    /// 关闭会话：idle/editing 收敛 closed（版本不变）；导出进行中拒绝；
    /// 已关闭重复关闭幂等返回既有记录；进行中导入的在途额度随关闭回收。
    @discardableResult
    public func closeSession(
        sessionID: SessionID,
        expectedVersion: Int64
    ) throws -> ScreenshotEditorSessionRecord {
        guard var state = sessions[sessionID] else {
            throw unknownSessionError(sessionID)
        }
        if state.status == .closed {
            return makeRecord(state)
        }
        guard state.status != .exporting else {
            throw PluginError.invalidState("导出进行中，拒绝关闭会话")
        }
        try ensureVersion(state, expectedVersion: expectedVersion)
        state.status = .closed
        state.activeImportBox = nil
        sessions[sessionID] = state
        return makeRecord(state)
    }

    // MARK: - 内部实现

    /// 编辑态守卫：会话须存在且为 editing，并通过乐观版本校验。
    private func editingState(
        sessionID: SessionID,
        expectedVersion: Int64
    ) throws -> SessionState {
        guard let state = sessions[sessionID] else {
            throw unknownSessionError(sessionID)
        }
        guard state.status == .editing else {
            throw PluginError.invalidState(
                "会话不在编辑中（当前状态 \(state.status.rawValue)）：\(sessionID.rawValue)")
        }
        try ensureVersion(state, expectedVersion: expectedVersion)
        return state
    }

    /// 乐观并发校验：期望版本与会话版本不一致以 revisionConflict 拒绝。
    func ensureVersion(
        _ state: SessionState,
        expectedVersion: Int64
    ) throws {
        guard state.version == expectedVersion else {
            throw revisionConflictError(expected: expectedVersion, actual: state.version)
        }
    }

    /// 提交一次可编辑变更：额度复核 → 入撤销栈（清重做）→ 版本递增。
    private func commitMutation(
        sessionID: SessionID,
        state: SessionState,
        candidate: EditableState
    ) throws -> ScreenshotEditorSessionRecord {
        let usage = committedUsageBytes(editable: candidate, preview: state.preview)
        guard usage <= limits.maxSessionBytes else {
            throw PluginError.quotaExceeded(
                "变更使会话总量 \(usage) 超过上限 \(limits.maxSessionBytes)")
        }
        var updated = state
        recordHistory(&updated, previous: state.editable)
        updated.editable = candidate
        updated.version += 1
        sessions[sessionID] = updated
        return makeRecord(updated)
    }

    /// 撤销/重做共用迁移：空栈拒绝；迁移后源帧变更则预览失效；版本递增。
    private func applyHistory(
        sessionID: SessionID,
        expectedVersion: Int64,
        undoing: Bool
    ) throws -> ScreenshotEditorSessionRecord {
        var state = try editingState(sessionID: sessionID, expectedVersion: expectedVersion)
        if undoing {
            guard let target = state.undoStack.popLast() else {
                throw PluginError.invalidState("无可撤销的历史（撤销栈为空）")
            }
            appendCapped(&state.redoStack, state.editable)
            applyEditable(target, to: &state)
        } else {
            guard let target = state.redoStack.popLast() else {
                throw PluginError.invalidState("无可重做的历史（重做栈为空）")
            }
            appendCapped(&state.undoStack, state.editable)
            applyEditable(target, to: &state)
        }
        state.version += 1
        sessions[sessionID] = state
        return makeRecord(state)
    }

    /// 应用历史可编辑状态（源帧变化时使既有预览失效）。
    private func applyEditable(_ target: EditableState, to state: inout SessionState) {
        if state.editable.sourceFrame != target.sourceFrame {
            state.preview = nil
        }
        state.editable = target
    }

    /// 新变更入撤销栈并清空重做栈（生产编辑器 recordUndo 同口径）。
    private func recordHistory(
        _ state: inout SessionState,
        previous: EditableState
    ) {
        appendCapped(&state.undoStack, previous)
        state.redoStack.removeAll()
    }

    /// 入栈并按深度上限裁剪最旧条目。
    private func appendCapped(
        _ stack: inout [EditableState],
        _ entry: EditableState
    ) {
        stack.append(entry)
        if stack.count > limits.maxHistoryDepth {
            stack.removeFirst(stack.count - limits.maxHistoryDepth)
        }
    }

    /// 清除指定导入的在途盒（额度即时回收；迟到导入不误清后续导入）。
    private func clearImportBox(
        sessionID: SessionID,
        box: ScreenshotEditorImportProgressBox
    ) {
        guard var state = sessions[sessionID], state.activeImportBox === box else { return }
        state.activeImportBox = nil
        sessions[sessionID] = state
    }

    /// 源帧交付校验：结构合法且单帧字节不超会话上限。
    private func validatedSourceFrame(
        _ frame: ScreenshotFrameDescriptor
    ) throws -> ScreenshotFrameDescriptor {
        try validateFrameStructure(frame)
        guard frame.byteCount <= limits.maxSessionBytes else {
            throw PluginError.quotaExceeded(
                "源帧字节数 \(frame.byteCount) 超过会话上限 \(limits.maxSessionBytes)")
        }
        return frame
    }

    /// 导入帧交付校验：结构合法且字节正文（出现时）与描述口径一致。
    private func validatedImportedFrame(
        _ imported: ScreenshotEditorImportedFrame
    ) throws -> ScreenshotFrameDescriptor {
        let descriptor = try validateFrameStructure(imported.descriptor)
        if let data = imported.data {
            guard !data.isEmpty, Int64(data.count) == descriptor.byteCount else {
                throw PluginError.invalidState(
                    "导入字节口径与帧描述不一致（正文 \(data.count) 字节，"
                        + "描述 \(descriptor.byteCount) 字节）")
            }
        }
        return descriptor
    }

    /// 帧结构校验：尺寸 / 字节 / 摘要 / 时间戳（对齐 T48 交付口径）。
    private func validateFrameStructure(
        _ frame: ScreenshotFrameDescriptor
    ) throws -> ScreenshotFrameDescriptor {
        guard frame.width > 0, frame.height > 0 else {
            throw PluginError.invalidState("源帧尺寸必须为正数")
        }
        guard frame.byteCount >= 1 else {
            throw PluginError.invalidState("源帧字节数必须为正数")
        }
        guard !frame.contentDigest.isEmpty else {
            throw PluginError.invalidState("源帧内容摘要不能为空")
        }
        guard frame.capturedAtMilliseconds >= 0 else {
            throw PluginError.invalidState("源帧时间戳不能为负数")
        }
        return frame
    }

    /// 已提交字节量：源帧 + 标注序列化 + 预览。
    func committedUsageBytes(
        editable: EditableState,
        preview: ScreenshotEditorPreviewInfo?
    ) -> Int64 {
        (editable.sourceFrame?.byteCount ?? 0)
            + serializedElementsBytes(editable.elements)
            + (preview?.byteCount ?? 0)
    }

    /// 标注清单的确定性序列化字节数（排序键 JSON；编码失败回退估算）。
    private func serializedElementsBytes(_ elements: [ScreenshotEditorElement]) -> Int64 {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if let data = try? encoder.encode(elements) {
            return Int64(data.count)
        }
        return Int64(elements.count) * 256
    }

    /// 记录快照（状态副本；已提交字节口径）。
    func makeRecord(_ state: SessionState) -> ScreenshotEditorSessionRecord {
        ScreenshotEditorSessionRecord(
            sessionID: state.sessionID,
            status: state.status,
            version: state.version,
            sourceFrame: state.editable.sourceFrame,
            elements: state.editable.elements,
            crop: state.editable.crop,
            zoomScale: state.editable.zoomScale,
            preview: state.preview,
            memoryUsageBytes: committedUsageBytes(
                editable: state.editable, preview: state.preview),
            createdAtMilliseconds: state.createdAtMilliseconds)
    }

    /// 签发唯一编辑会话标识；已用标识永不复用。
    private func mintSessionID() -> SessionID {
        while true {
            let raw = "editor-" + UUID().uuidString.lowercased()
            guard issuedSessionIDs.insert(raw).inserted,
                let sessionID = try? SessionID(raw) else {
                continue
            }
            return sessionID
        }
    }

    // MARK: 结构化错误

    func unknownSessionError(_ sessionID: SessionID) -> PluginError {
        PluginError.invalidState("未知截图编辑会话：\(sessionID.rawValue)")
    }

    private func revisionConflictError(expected: Int64, actual: Int64) -> PluginError {
        PluginError.revisionConflict(
            "会话版本冲突（期望 \(expected)，实际 \(actual)），更新已拒绝")
    }

    /// 缝隙错误只透传 PluginError；其余错误统一包装为不可用。
    func wrapSeamError(_ error: Error, context: String) -> PluginError {
        if let pluginError = error as? PluginError { return pluginError }
        return PluginError.dependencyUnavailable(context)
    }
}
