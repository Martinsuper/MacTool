//
// WorkflowExecutorTypes.swift
// MacTool 插件平台 · PluginKernel 模块 · Workflows
//
// 声明式工作流执行器（T43，docs/plugin-implementation-tasks.md T43；
// docs/plugin-development.md 第 3、9 节）的公开接缝与结构化结果类型：
// - WorkflowNodeExecuting：节点执行缝隙——按命令 ID + 已映射参数调用
//   注入的执行实现（App 层接到宿主既有命令入口）；执行器自身不执行
//   工作流定义中的任何代码文本，节点命令仅以冻结模型的命令引用识别；
// - WorkflowRunOptions：节点默认期限与工作流总期限（相对运行时长，
//   经注入时钟竞速，绝不使用真实等待原语）；
// - WorkflowRunResult / WorkflowNodeResult：只含节点状态、失败类别与
//   注入时钟测得的耗时；失败说明经脱敏摘要处理，绝不回显参数正文；
// - WorkflowDiagnosticRedactor：与 PlatformServices
//   DiagnosticsRedactor 同口径的脱敏摘要（本模块不得导入
//   PlatformServices，故内核内复刻同组模式常量；只遮蔽值、保留键名）。
//
// 本文件只导入 Foundation 与 PluginSDK，不依赖任何宿主业务类型。
// 脱敏正则均为编译期常量，构造失败属编程错误而非运行时输入，故豁免 force_try。
// swiftlint:disable force_try

import Foundation
import PluginSDK

// MARK: - 节点执行缝隙

/// 节点执行上下文：标识本次工作流运行与节点在拓扑序中的位置。
public struct WorkflowNodeExecutionContext: Sendable, Equatable {
    /// 工作流 ID（定义 id）。
    public let workflowID: String
    /// 节点 ID。
    public let nodeID: String
    /// 节点引用的命令 ID。
    public let commandID: CommandID
    /// 节点在确定性拓扑序中的下标（从 0 起）。
    public let topologicalIndex: Int
    /// 工作流剩余总期限（毫秒）；未设总期限时为 nil。
    public let remainingOverallMilliseconds: Int64?

    /// 公开构造。
    public init(
        workflowID: String,
        nodeID: String,
        commandID: CommandID,
        topologicalIndex: Int,
        remainingOverallMilliseconds: Int64?
    ) {
        self.workflowID = workflowID
        self.nodeID = nodeID
        self.commandID = commandID
        self.topologicalIndex = topologicalIndex
        self.remainingOverallMilliseconds = remainingOverallMilliseconds
    }
}

/// 节点执行缝隙：以已映射参数执行单个命令节点并返回其 JSON 输出。
/// 实现方（App 接线层）负责单插件激活与命令分发；本协议只承载
/// “命令 ID + 参数 → 输出值”，不暴露任何宿主对象。
public protocol WorkflowNodeExecuting: Sendable {
    /// 执行一个命令节点；参数已完成 `${node.<id>.output}` 映射替换。
    func executeNode(
        commandID: CommandID,
        params: [String: JSONValue],
        context: WorkflowNodeExecutionContext
    ) async throws -> JSONValue
}

// MARK: - 运行选项

/// 工作流运行选项：节点默认期限与总期限（均经注入时钟执行）。
public struct WorkflowRunOptions: Sendable, Equatable {
    /// 工作流总期限时长（毫秒，相对于运行起点）；nil 表示不限总期限。
    /// 期限到达时停止后续节点，总结果以 deadlineExceeded 汇总。
    public let overallDeadlineMilliseconds: Int64?
    /// 节点未声明 timeoutMs 时的默认节点期限（毫秒）。
    public let defaultNodeTimeoutMilliseconds: Int64

    /// 公开构造；默认节点期限与协议命令默认期限一致（30 秒）。
    public init(
        overallDeadlineMilliseconds: Int64? = nil,
        defaultNodeTimeoutMilliseconds: Int64 = 30_000
    ) {
        self.overallDeadlineMilliseconds = overallDeadlineMilliseconds
        self.defaultNodeTimeoutMilliseconds = defaultNodeTimeoutMilliseconds
    }
}

// MARK: - 状态与类别

/// 工作流整体状态：全成功 / 部分成功（continue 且有失败）/ 失败；
/// 另有父任务取消的 cancelled 与预执行结构化拒绝的 rejected。
public enum WorkflowRunStatus: String, Sendable, Equatable, CaseIterable {
    /// 全部节点成功（且最终输出通过 outputSchema 校验，如声明）。
    case succeeded
    /// continue 策略下有失败/跳过，但至少一个汇点成功交付部分输出。
    case partiallySucceeded
    /// abort 中止、总期限到达、输出校验失败或无汇点成功。
    case failed
    /// 父任务取消：已在途节点协作取消，后续节点不执行。
    case cancelled
    /// 预执行校验失败（非法图/输入不符），零节点执行、零副作用。
    case rejected
}

/// 单节点状态。
public enum WorkflowNodeStatus: String, Sendable, Equatable, CaseIterable {
    /// 节点成功完成并登记输出。
    case succeeded
    /// 节点执行失败（类别见 failureCategory）。
    case failed
    /// 节点未执行：依赖未成功、abort 后未达、期限后未达等。
    case skipped
    /// 节点在途时父任务取消并协作取消。
    case cancelled
}

/// 工作流失败类别：覆盖平台保留错误类别（原始值与 PluginError.kind
/// 一致）与执行器自身类别（invalidWorkflow / inputValidation /
/// outputValidation / timeout）。
public enum WorkflowFailureCategory: String, Sendable, Equatable, CaseIterable {
    /// 工作流定义未通过冻结校验（环、悬挂、重复、无效引用形态等）。
    case invalidWorkflow
    /// 工作流输入未通过 inputSchema 校验（预执行拒绝）。
    case inputValidation
    /// 最终汇点输出未通过 outputSchema 校验（运行时失败）。
    case outputValidation
    /// 节点超时（注入时钟竞速胜出）；类别字面量为 timeout。
    case timeout
    /// 总期限到达（级别汇总），或执行缝隙抛出的期限已到类别。
    case deadlineExceeded
    /// 节点命令不在本轮授权命令集内，零调用拒绝（非授权不继承）。
    case permissionDenied
    /// 依赖节点未成功而跳过（显式 dependsOn 或隐式参数引用）。
    case dependencyUnavailable
    /// 父任务取消或节点协作取消。
    case cancelled
    /// 状态机或调用形态非法。
    case invalidState
    /// 业务失败（含应用错误代码映射与非结构化错误兜底）。
    case businessFailure
    /// 副作用结果不明（禁止自动重试）。
    case outcomeUnknown
    /// 资源或句柄已失效。
    case resourceExpired
    /// 额度或并发超出限制。
    case quotaExceeded
    /// 旧代次结果不再生效。
    case staleGeneration
    /// 配置版本并发冲突。
    case revisionConflict
}

// MARK: - 节点与运行结果

/// 单节点结果：只含状态、失败类别、注入时钟耗时与脱敏摘要，
/// 不含参数正文与节点输出正文（输出只经最终汇点对象交付）。
public struct WorkflowNodeResult: Sendable, Equatable {
    /// 节点 ID。
    public let nodeID: String
    /// 节点状态。
    public let status: WorkflowNodeStatus
    /// 失败类别；成功时为 nil，跳过时可为 nil（abort 后未达）。
    public let failureCategory: WorkflowFailureCategory?
    /// 节点耗时（毫秒，注入时钟测得）；未执行节点为 0。
    public let durationMilliseconds: Int64
    /// 脱敏摘要（仅失败/取消节点携带；经 WorkflowDiagnosticRedactor
    /// 处理，绝不回显参数或输出正文中的秘密形态）。
    public let summary: String?

    /// 公开构造。
    public init(
        nodeID: String,
        status: WorkflowNodeStatus,
        failureCategory: WorkflowFailureCategory?,
        durationMilliseconds: Int64,
        summary: String?
    ) {
        self.nodeID = nodeID
        self.status = status
        self.failureCategory = failureCategory
        self.durationMilliseconds = durationMilliseconds
        self.summary = summary
    }
}

/// 工作流运行结构化结果：状态、类别、逐节点记录与最终输出。
/// 始终以返回值表达（含预执行拒绝与取消），不抛错——调用方据
/// status 精确区分全成功 / 部分成功 / 失败 / 取消 / 拒绝。
public struct WorkflowRunResult: Sendable, Equatable {
    /// 工作流 ID（定义 id）。
    public let workflowID: String
    /// 整体状态。
    public let status: WorkflowRunStatus
    /// 整体失败类别汇总；succeeded / partiallySucceeded 时为 nil
    /// （逐节点类别见 nodeResults）。
    public let failureCategory: WorkflowFailureCategory?
    /// 逐节点结果（按确定性拓扑序；预执行拒绝时为空）。
    public let nodeResults: [WorkflowNodeResult]
    /// 最终输出：以无下游依赖的汇点节点成功输出组装的对象（键为
    /// 节点 ID，按定义声明序确定）；仅 succeeded /
    /// partiallySucceeded 且至少一个汇点成功时非 nil。
    public let output: JSONValue?
    /// 预执行拒绝问题清单（已脱敏摘要）；非 rejected 时为空。
    public let rejectionIssues: [String]
    /// 总耗时（毫秒，注入时钟测得）。
    public let durationMilliseconds: Int64

    /// 公开构造。
    public init(
        workflowID: String,
        status: WorkflowRunStatus,
        failureCategory: WorkflowFailureCategory?,
        nodeResults: [WorkflowNodeResult],
        output: JSONValue?,
        rejectionIssues: [String],
        durationMilliseconds: Int64
    ) {
        self.workflowID = workflowID
        self.status = status
        self.failureCategory = failureCategory
        self.nodeResults = nodeResults
        self.output = output
        self.rejectionIssues = rejectionIssues
        self.durationMilliseconds = durationMilliseconds
    }

    /// 按节点 ID 查询记录。
    public func nodeResult(for nodeID: String) -> WorkflowNodeResult? {
        nodeResults.first { $0.nodeID == nodeID }
    }
}

// MARK: - 脱敏摘要（与既有诊断脱敏口径一致）

/// 工作流诊断脱敏器：与 PlatformServices 的 DiagnosticsRedactor
/// 同口径（私钥块、Bearer 令牌、私密键值、URL 内嵌凭据、JWT 与
/// 常见平台令牌一律遮蔽，保留键名与结构）；摘要写入前先脱敏再
/// 截断。本模块不得导入 PlatformServices，故模式在内核内复刻。
enum WorkflowDiagnosticRedactor {
    /// 遮蔽标记（与既有脱敏口径一致）。
    static let redactionMarker = "[REDACTED]"

    /// 摘要默认最大字符数（Unicode 字符计，与既有口径一致）。
    static let defaultMaximumSummaryLength = 256

    // 模式均为编译期常量；构造失败属于编程错误而非插件输入，
    // 故使用 try! 固定编译，运行时不处理插件提供的模式文本。
    private static let privateKeyBlockPattern = try! NSRegularExpression(
        pattern: "-----BEGIN[^\\n]*PRIVATE KEY-----[\\s\\S]*?-----END[^\\n]*PRIVATE KEY-----",
        options: [.caseInsensitive]
    )
    private static let privateKeyHeaderPattern = try! NSRegularExpression(
        pattern: "-----BEGIN[^\\n]*PRIVATE KEY-----",
        options: [.caseInsensitive]
    )
    private static let bearerPattern = try! NSRegularExpression(
        pattern: "\\bBearer\\s+[A-Za-z0-9._~+\\-/=]+",
        options: [.caseInsensitive]
    )
    private static let privateKeyValuePattern = try! NSRegularExpression(
        pattern: "\"?\\b(api[_\\-]?key|access[_\\-]?token|refresh[_\\-]?token|id[_\\-]?token|"
            + "auth[_\\-]?token|token|secret|client[_\\-]?secret|password|passwd|pwd|"
            + "authorization|private[_\\-]?key)\\b\"?\\s*[:=]\\s*"
            + "(\"[^\"]*\"|'[^']*'|[^\\s,;&\\]}'\"]+)",
        options: [.caseInsensitive]
    )
    private static let urlCredentialPattern = try! NSRegularExpression(
        pattern: "://([^\\s:/?#@]+):([^\\s@/?#]+)@",
        options: []
    )
    private static let jwtPattern = try! NSRegularExpression(
        pattern: "\\beyJ[A-Za-z0-9_\\-]+\\.[A-Za-z0-9_\\-]+\\.[A-Za-z0-9_\\-]+",
        options: []
    )
    private static let skPattern = try! NSRegularExpression(
        pattern: "\\bsk-[A-Za-z0-9_\\-]+",
        options: [.caseInsensitive]
    )
    private static let awsKeyPattern = try! NSRegularExpression(
        pattern: "\\b(?:AKIA|ASIA|ABIA|ACCA)[0-9A-Z]{8,}\\b",
        options: []
    )
    private static let platformTokenPattern = try! NSRegularExpression(
        pattern: "\\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9_]{8,}\\b|\\bxox[baprs]-[A-Za-z0-9\\-]{8,}\\b",
        options: []
    )
// swiftlint:enable force_try

    /// 脱敏并截断为诊断摘要：先脱敏、后截断，超限以省略号收尾。
    static func summarize(
        _ text: String,
        maximumLength: Int = defaultMaximumSummaryLength
    ) -> String {
        let limit = max(1, maximumLength)
        let redacted = redact(text)
        guard redacted.count > limit else { return redacted }
        return String(redacted.prefix(limit - 1)) + "…"
    }

    /// 对任意诊断文本脱敏（不截断）。
    static func redact(_ text: String) -> String {
        var result = text
        // 私钥块必须最先处理：整块抹除，避免逐行残留基64正文。
        result = replacing(privateKeyBlockPattern, in: result, with: redactionMarker)
        result = replacing(privateKeyHeaderPattern, in: result, with: redactionMarker)
        result = replacing(bearerPattern, in: result, with: "Bearer \(redactionMarker)")
        // 私密键值：保留键名（如 token=）便于定位，仅遮蔽值。
        result = replacing(privateKeyValuePattern, in: result, with: "$1=\(redactionMarker)")
        result = replacing(urlCredentialPattern, in: result, with: "://$1:\(redactionMarker)@")
        result = replacing(jwtPattern, in: result, with: redactionMarker)
        result = replacing(skPattern, in: result, with: redactionMarker)
        result = replacing(awsKeyPattern, in: result, with: redactionMarker)
        result = replacing(platformTokenPattern, in: result, with: redactionMarker)
        return result
    }

    private static func replacing(
        _ regex: NSRegularExpression, in text: String, with template: String
    ) -> String {
        regex.stringByReplacingMatches(
            in: text,
            range: NSRange(text.startIndex..., in: text),
            withTemplate: template
        )
    }
}
