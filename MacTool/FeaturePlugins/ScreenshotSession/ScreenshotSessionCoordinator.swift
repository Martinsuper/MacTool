//
// ScreenshotSessionCoordinator.swift
// MacTool 插件平台 · FeaturePlugins 模块 · ScreenshotSession
//
// 截图会话协调器（T48，docs/plugin-implementation-tasks.md T48）：
// - actor 串行会话状态：创建（权限 granted 且目标存在才建会）、单帧
//   采集恰一次、取消收敛无帧、结束幂等关闭覆盖令牌恰一次；
// - 同一目标同时仅一活跃会话：冲突以结构化错误拒绝（不排队），
//   活跃会话终结后同目标可再建，不同目标可并行；多显示器枚举
//   按标识确定性排序；未知会话一切操作结构化拒绝；
// - 取消与结束竞态恰一次终结：终态在 actor 同步段内先行认领
//   （含覆盖令牌关闭认领），终态认领后的迟到帧一律丢弃；
//   采集中任务取消时确定性收敛为已取消且不保留帧；
// - 等待与采集全经可注入缝隙，本层不使用真实睡眠或轮询。
//

import Foundation
import PluginSDK

/// 截图会话协调器：枚举与权限门禁、独占会话、单帧采集与终态收敛。
/// 全部会话状态由 actor 串行保护；缝隙等待期间 actor 可重入，
/// 因此采集中并发的结束/取消请求能先行认领终态（迟到帧被丢弃）。
public actor ScreenshotSessionCoordinator {
    /// 绑定能力标识（截图采集能力，如 `screen.capture`）。
    public let capabilityID: CapabilityID
    /// 帧字节上限策略。
    public let frameByteLimitPolicy: ScreenshotFrameByteLimitPolicy

    private let clock: any OperationClock
    private let targetEnumerator: any ScreenshotTargetEnumerating
    private let frameCapturer: any ScreenshotFrameCapturing
    private let permissionQuery: any ScreenshotPermissionQuerying
    private let overlayPresenter: any ScreenshotOverlayPresenting

    /// 会话运行期状态（actor 隔离；对外只暴露值类型记录快照）。
    private struct SessionState {
        let sessionID: SessionID
        let target: ScreenshotTarget
        let createdAtMilliseconds: Int64
        var status: ScreenshotSessionStatus
        var frame: ScreenshotFrameDescriptor?
        var overlayToken: ScreenshotOverlayToken?
        /// 覆盖令牌关闭是否已被认领（保证恰一次关闭）。
        var overlayCloseClaimed: Bool
        /// 采集世代：每次采集递增，迟到帧按世代核销。
        var captureGeneration: Int
    }

    private var sessions: [SessionID: SessionState] = [:]
    /// 目标 → 活跃会话（仅非终态会话占用，保证同目标独占）。
    private var activeSessionByTarget: [ScreenshotTarget: SessionID] = [:]
    private var issuedSessionIDs: Set<String> = []

    /// 公开构造；装配层注入时钟与四组缝隙，能力标识即权限门禁口径。
    public init(
        capabilityID: CapabilityID,
        clock: any OperationClock,
        targetEnumerator: any ScreenshotTargetEnumerating,
        frameCapturer: any ScreenshotFrameCapturing,
        permissionQuery: any ScreenshotPermissionQuerying,
        overlayPresenter: any ScreenshotOverlayPresenting,
        frameByteLimitPolicy: ScreenshotFrameByteLimitPolicy = .standard
    ) {
        self.capabilityID = capabilityID
        self.clock = clock
        self.targetEnumerator = targetEnumerator
        self.frameCapturer = frameCapturer
        self.permissionQuery = permissionQuery
        self.overlayPresenter = overlayPresenter
        self.frameByteLimitPolicy = frameByteLimitPolicy
    }

    // MARK: - 诊断

    /// 活跃（非终态）会话数量。
    public var activeSessionCount: Int {
        sessions.values.filter { !$0.status.isTerminal }.count
    }

    /// 活跃会话记录（按会话标识排序）。
    public func activeSessionRecords() -> [ScreenshotSessionRecord] {
        sessions.values
            .filter { !$0.status.isTerminal }
            .map(makeRecord)
            .sorted { $0.sessionID.rawValue < $1.sessionID.rawValue }
    }

    /// 查询会话记录；未知会话结构化拒绝。
    public func sessionRecord(_ sessionID: SessionID) throws -> ScreenshotSessionRecord {
        guard let state = sessions[sessionID] else {
            throw unknownSessionError(sessionID)
        }
        return makeRecord(state)
    }

    // MARK: - 枚举（权限门禁 + 确定性排序）

    /// 枚举显示器：权限未授予时拒绝且不触达枚举后端；结果按
    /// （标识、标签、尺寸）确定性排序。
    public func listDisplays() async throws -> [ScreenshotDisplayInfo] {
        try await ensureScreenCaptureGranted()
        return try await fetchDisplays()
    }

    /// 枚举窗口：权限未授予时拒绝且不触达枚举后端；结果按标识排序。
    public func listWindows() async throws -> [ScreenshotWindowInfo] {
        try await ensureScreenCaptureGranted()
        return try await fetchWindows()
    }

    // MARK: - 创建会话

    /// 创建会话：权限必须为 granted（否则 permissionDenied 且枚举/
    /// 采集/呈现后端零调用），目标必须存在（否则 invalidState），
    /// 同一目标同时仅一活跃会话（冲突结构化拒绝，可在活跃会话
    /// 终结后重试）。覆盖窗口在创建时呈现，令牌记入会话记录。
    public func createSession(
        target: ScreenshotTarget
    ) async throws -> ScreenshotSessionRecord {
        try await ensureScreenCaptureGranted()
        guard !target.identifier.isEmpty else {
            throw PluginError.invalidState("采集目标标识不能为空")
        }
        let size: ScreenshotSize
        switch target {
        case .display:
            let displays = try await fetchDisplays()
            guard let found = displays.first(where: { $0.id == target.identifier }) else {
                throw PluginError.invalidState("采集目标不存在：\(target.identifier)")
            }
            size = found.size
        case .window:
            let windows = try await fetchWindows()
            guard let found = windows.first(where: { $0.id == target.identifier }) else {
                throw PluginError.invalidState("采集目标不存在：\(target.identifier)")
            }
            size = found.bounds.size
        }

        // 同步段：独占检查与占位登记之间无挂起，保证同目标至多一活跃会话。
        guard activeSessionByTarget[target] == nil else {
            throw targetBusyError(target)
        }
        let sessionID = mintSessionID()
        sessions[sessionID] = SessionState(
            sessionID: sessionID,
            target: target,
            createdAtMilliseconds: clock.nowMilliseconds,
            status: .created,
            frame: nil,
            overlayToken: nil,
            overlayCloseClaimed: false,
            captureGeneration: 0
        )
        activeSessionByTarget[target] = sessionID

        // 呈现覆盖窗口（挂起期间 actor 可重入；终态竞态在呈现后核销）。
        let overlayToken: ScreenshotOverlayToken
        do {
            overlayToken = try await overlayPresenter.presentOverlay(
                target: target, size: size
            )
        } catch is CancellationError {
            rollbackUnpresentedSession(sessionID)
            throw PluginError.cancelled("创建截图会话期间任务已取消")
        } catch {
            rollbackUnpresentedSession(sessionID)
            throw wrapBackendError(error, context: "截图覆盖窗口呈现失败")
        }
        guard !overlayToken.rawValue.isEmpty else {
            rollbackUnpresentedSession(sessionID)
            throw PluginError.invalidState("截图覆盖窗口呈现返回空令牌")
        }

        // 同步段收尾：期间若已被终结认领（覆盖令牌尚未记入账），
        // 由创建路径认领并关闭本次呈现的令牌（恰一次），再拒绝建会。
        guard var state = sessions[sessionID] else {
            try? await overlayPresenter.closeOverlay(token: overlayToken)
            throw PluginError.invalidState("截图会话已失效：\(sessionID.rawValue)")
        }
        if state.status.isTerminal {
            state.overlayCloseClaimed = true
            sessions[sessionID] = state
            try? await overlayPresenter.closeOverlay(token: overlayToken)
            throw PluginError.invalidState(
                "截图会话已在创建期间终结：\(sessionID.rawValue)"
            )
        }
        if Task.isCancelled {
            rollbackUnpresentedSession(sessionID)
            try? await overlayPresenter.closeOverlay(token: overlayToken)
            throw PluginError.cancelled("创建截图会话期间任务已取消")
        }
        state.overlayToken = overlayToken
        sessions[sessionID] = state
        return makeRecord(state)
    }

    // MARK: - 单帧采集（恰一次）

    /// 采集恰一帧：已捕获再采、采集中并发再采与终态会话采集一律
    /// 结构化拒绝。采集中任务取消时收敛为已取消且无帧滞留；
    /// 结束/取消先行认领终态后，迟到帧一律丢弃不回填。
    /// 后端失败与超限帧拒绝交付后会话回到已创建（可重试采集）。
    public func capture(sessionID: SessionID) async throws -> ScreenshotFrameDescriptor {
        guard let existing = sessions[sessionID] else {
            throw unknownSessionError(sessionID)
        }
        guard existing.status == .created else {
            throw captureRejectedError(existing)
        }
        try await ensureScreenCaptureGranted()

        // 同步段：重核状态并翻转为采集中，并递增采集世代。
        guard var state = sessions[sessionID] else {
            throw unknownSessionError(sessionID)
        }
        guard state.status == .created else {
            throw captureRejectedError(state)
        }
        state.status = .capturing
        state.captureGeneration += 1
        let generation = state.captureGeneration
        let target = state.target
        sessions[sessionID] = state

        let frame: ScreenshotFrameDescriptor
        do {
            frame = try await frameCapturer.captureFrame(target: target)
        } catch is CancellationError {
            await convergeCancelled(sessionID: sessionID, generation: generation)
            throw PluginError.cancelled("截图采集任务已取消")
        } catch {
            revertCapturingToCreated(sessionID: sessionID, generation: generation)
            throw wrapBackendError(error, context: "截图单帧采集失败")
        }
        if Task.isCancelled {
            await convergeCancelled(sessionID: sessionID, generation: generation)
            throw PluginError.cancelled("截图采集任务已取消")
        }

        // 同步段提交：仍在采集中且世代一致才交付；否则已终结认领，
        // 迟到帧丢弃（取消场景下不保留在记录中）。
        guard var current = sessions[sessionID] else {
            throw unknownSessionError(sessionID)
        }
        guard current.status == .capturing, current.captureGeneration == generation else {
            throw lateFrameError(current.status)
        }
        do {
            try validateFrame(frame, target: target)
        } catch {
            current.status = .created
            sessions[sessionID] = current
            throw error
        }
        current.frame = frame
        current.status = .captured
        sessions[sessionID] = current
        return frame
    }

    // MARK: - 结束与取消（恰一次终结）

    /// 结束会话（幂等）：首次终结认领关闭覆盖令牌恰一次并释放
    /// 同目标独占；重复结束直接返回既有终态记录，不重复关闭。
    /// 已捕获的帧在结束后仍保留于记录中。
    public func endSession(_ sessionID: SessionID) async throws -> ScreenshotSessionRecord {
        guard sessions[sessionID] != nil else {
            throw unknownSessionError(sessionID)
        }
        guard let claimed = claimTerminal(sessionID: sessionID, kind: .ended) else {
            throw unknownSessionError(sessionID)
        }
        if let token = claimed.tokenToClose {
            try? await overlayPresenter.closeOverlay(token: token)
        }
        return claimed.record
    }

    /// 取消会话（幂等）：与结束竞态时至多一终态胜出，胜出方认领
    /// 唯一终态与覆盖令牌关闭；取消必不保留帧。
    public func cancelSession(_ sessionID: SessionID) async throws -> ScreenshotSessionRecord {
        guard sessions[sessionID] != nil else {
            throw unknownSessionError(sessionID)
        }
        guard let claimed = claimTerminal(sessionID: sessionID, kind: .cancelled) else {
            throw unknownSessionError(sessionID)
        }
        if let token = claimed.tokenToClose {
            try? await overlayPresenter.closeOverlay(token: token)
        }
        return claimed.record
    }

    // MARK: - 内部实现

    /// 同步终态认领：actor 同步段内完成状态、独占释放、覆盖令牌
    /// 关闭认领与记录快照；已终态会话直接返回既有记录（无新关闭）。
    private func claimTerminal(
        sessionID: SessionID, kind: ScreenshotSessionStatus
    ) -> (record: ScreenshotSessionRecord, tokenToClose: ScreenshotOverlayToken?)? {
        guard var state = sessions[sessionID] else { return nil }
        guard !state.status.isTerminal else {
            return (record: makeRecord(state), tokenToClose: nil)
        }
        state.status = kind
        if kind == .cancelled { state.frame = nil }
        if activeSessionByTarget[state.target] == sessionID {
            activeSessionByTarget.removeValue(forKey: state.target)
        }
        var tokenToClose: ScreenshotOverlayToken?
        if let token = state.overlayToken, !state.overlayCloseClaimed {
            state.overlayCloseClaimed = true
            tokenToClose = token
        }
        sessions[sessionID] = state
        return (record: makeRecord(state), tokenToClose: tokenToClose)
    }

    /// 采集中任务取消的收敛：世代仍一致时认领取消终态并关闭令牌。
    private func convergeCancelled(sessionID: SessionID, generation: Int) async {
        guard var state = sessions[sessionID],
            state.status == .capturing, state.captureGeneration == generation else {
            return
        }
        state.status = .cancelled
        state.frame = nil
        if activeSessionByTarget[state.target] == sessionID {
            activeSessionByTarget.removeValue(forKey: state.target)
        }
        var tokenToClose: ScreenshotOverlayToken?
        if let token = state.overlayToken, !state.overlayCloseClaimed {
            state.overlayCloseClaimed = true
            tokenToClose = token
        }
        sessions[sessionID] = state
        if let tokenToClose {
            try? await overlayPresenter.closeOverlay(token: tokenToClose)
        }
    }

    /// 采集失败的回滚：世代仍一致且仍在采集中时回到已创建。
    private func revertCapturingToCreated(sessionID: SessionID, generation: Int) {
        guard var state = sessions[sessionID],
            state.status == .capturing, state.captureGeneration == generation else {
            return
        }
        state.status = .created
        sessions[sessionID] = state
    }

    /// 创建失败回滚：未终结的预登记会话整体移除并释放同目标独占。
    private func rollbackUnpresentedSession(_ sessionID: SessionID) {
        guard let state = sessions[sessionID], !state.status.isTerminal else { return }
        sessions.removeValue(forKey: sessionID)
        if activeSessionByTarget[state.target] == sessionID {
            activeSessionByTarget.removeValue(forKey: state.target)
        }
    }

    /// 枚举显示器原始通道：包装后端错误并校验元数据（确定性排序）。
    private func fetchDisplays() async throws -> [ScreenshotDisplayInfo] {
        let raw: [ScreenshotDisplayInfo]
        do {
            raw = try await targetEnumerator.listDisplays()
        } catch is CancellationError {
            throw PluginError.cancelled("枚举显示器期间任务已取消")
        } catch {
            throw wrapBackendError(error, context: "显示器枚举后端不可用")
        }
        for display in raw {
            guard !display.id.isEmpty else {
                throw PluginError.invalidState("显示器标识不能为空")
            }
            guard display.size.width > 0, display.size.height > 0 else {
                throw PluginError.invalidState(
                    "显示器尺寸必须为正数（id: \(display.id)）"
                )
            }
        }
        return raw.sorted { left, right in
            if left.id != right.id { return left.id < right.id }
            if left.label != right.label { return left.label < right.label }
            if left.size.width != right.size.width {
                return left.size.width < right.size.width
            }
            if left.size.height != right.size.height {
                return left.size.height < right.size.height
            }
            return left.isMain && !right.isMain
        }
    }

    /// 枚举窗口原始通道：包装后端错误并校验元数据（按标识排序）。
    private func fetchWindows() async throws -> [ScreenshotWindowInfo] {
        let raw: [ScreenshotWindowInfo]
        do {
            raw = try await targetEnumerator.listWindows()
        } catch is CancellationError {
            throw PluginError.cancelled("枚举窗口期间任务已取消")
        } catch {
            throw wrapBackendError(error, context: "窗口枚举后端不可用")
        }
        for window in raw {
            guard !window.id.isEmpty else {
                throw PluginError.invalidState("窗口标识不能为空")
            }
            guard window.bounds.width > 0, window.bounds.height > 0 else {
                throw PluginError.invalidState(
                    "窗口边界尺寸必须为正数（id: \(window.id)）"
                )
            }
        }
        return raw.sorted { left, right in
            if left.id != right.id { return left.id < right.id }
            if left.owningApplicationLabel != right.owningApplicationLabel {
                return left.owningApplicationLabel < right.owningApplicationLabel
            }
            if left.titleDigest != right.titleDigest {
                return left.titleDigest < right.titleDigest
            }
            if left.bounds.x != right.bounds.x { return left.bounds.x < right.bounds.x }
            if left.bounds.y != right.bounds.y { return left.bounds.y < right.bounds.y }
            if left.bounds.width != right.bounds.width {
                return left.bounds.width < right.bounds.width
            }
            return left.bounds.height < right.bounds.height
        }
    }

    /// 权限门禁：绑定能力必须同时匹配且状态为 granted，只读查询。
    private func ensureScreenCaptureGranted() async throws {
        let snapshot = await permissionQuery.screenCapturePermissionSnapshot()
        guard snapshot.capabilityID == capabilityID,
            snapshot.status == .granted else {
            throw PluginError.permissionDenied(
                "截图采集权限未授予（能力 \(capabilityID.rawValue)："
                    + "\(snapshot.status.rawValue)）"
            )
        }
    }

    /// 帧交付前校验：目标一致、尺寸为正、字节量在策略内、摘要
    /// 非空、时间戳非负；超限以 quotaExceeded 拒绝。
    private func validateFrame(
        _ frame: ScreenshotFrameDescriptor, target: ScreenshotTarget
    ) throws {
        guard frame.target == target else {
            throw PluginError.invalidState("采集帧目标与会话目标不一致")
        }
        guard frame.width > 0, frame.height > 0 else {
            throw PluginError.invalidState("采集帧尺寸必须为正数")
        }
        guard frame.byteCount >= 1 else {
            throw PluginError.invalidState("采集帧字节数必须为正数")
        }
        guard frame.byteCount <= frameByteLimitPolicy.maxBytes else {
            throw PluginError.quotaExceeded(
                "采集帧字节数 \(frame.byteCount) 超过上限 "
                    + "\(frameByteLimitPolicy.maxBytes)"
            )
        }
        guard !frame.contentDigest.isEmpty else {
            throw PluginError.invalidState("采集帧内容摘要不能为空")
        }
        guard frame.capturedAtMilliseconds >= 0 else {
            throw PluginError.invalidState("采集帧时间戳不能为负数")
        }
    }

    /// 记录快照（状态副本；终态记录的帧语义由状态迁移规则保证）。
    private func makeRecord(_ state: SessionState) -> ScreenshotSessionRecord {
        ScreenshotSessionRecord(
            sessionID: state.sessionID,
            target: state.target,
            status: state.status,
            frame: state.frame,
            createdAtMilliseconds: state.createdAtMilliseconds,
            overlayToken: state.overlayToken
        )
    }

    /// 签发唯一会话标识；已用标识永不复用。
    private func mintSessionID() -> SessionID {
        while true {
            let raw = "screenshot-" + UUID().uuidString.lowercased()
            guard issuedSessionIDs.insert(raw).inserted,
                let sessionID = try? SessionID(raw) else {
                continue
            }
            return sessionID
        }
    }

    // MARK: 结构化错误

    private func unknownSessionError(_ sessionID: SessionID) -> PluginError {
        PluginError.invalidState("未知截图会话：\(sessionID.rawValue)")
    }

    private func targetBusyError(_ target: ScreenshotTarget) -> PluginError {
        PluginError(
            kind: .invalidState,
            message: "同一采集目标已存在活跃截图会话：\(target.identifier)",
            outcome: .none,
            retry: .afterUserAction
        )
    }

    private func captureRejectedError(_ state: SessionState) -> PluginError {
        switch state.status {
        case .created:
            return PluginError.invalidState(
                "截图会话状态异常：\(state.sessionID.rawValue)"
            )
        case .capturing:
            return PluginError.invalidState(
                "截图会话正在采集中：\(state.sessionID.rawValue)"
            )
        case .captured:
            return PluginError.invalidState(
                "截图会话已捕获一帧，恰一次采集已完成：\(state.sessionID.rawValue)"
            )
        case .ended:
            return PluginError.invalidState(
                "截图会话已结束：\(state.sessionID.rawValue)"
            )
        case .cancelled:
            return PluginError.invalidState(
                "截图会话已取消：\(state.sessionID.rawValue)"
            )
        }
    }

    private func lateFrameError(_ status: ScreenshotSessionStatus) -> PluginError {
        switch status {
        case .cancelled:
            return PluginError.cancelled("截图会话已取消，迟到帧已丢弃")
        case .captured:
            return PluginError.invalidState("迟到帧已丢弃：会话状态已变更")
        default:
            return PluginError.invalidState("截图会话已终结，迟到帧已丢弃")
        }
    }

    /// 后端错误只透传 PluginError；其余错误统一包装为不可用。
    private func wrapBackendError(_ error: Error, context: String) -> PluginError {
        if let pluginError = error as? PluginError { return pluginError }
        return PluginError.dependencyUnavailable(context)
    }
}
