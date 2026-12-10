//
// WorkflowExecutor.swift
// MacTool 插件平台 · PluginKernel 模块 · Workflows
//
// 声明式工作流执行器（T43，docs/plugin-implementation-tasks.md T43；
// docs/plugin-development.md 第 3、9 节；冻结模型见 PluginSDK 的
// WorkflowModels / WorkflowValidator）：
// - 预执行校验：WorkflowValidator 全量校验定义（唯一性、悬挂依赖、
//   环、参数引用、自引用与命令引用形态）；输入对 inputSchema 校验；
//   拓扑序确定性计算（隐式参数引用一并计入排序边，引用边环拒绝）。
//   任一失败在执行任何节点前结构化拒绝（WorkflowRunStatus.rejected）。
// - 参数映射：节点 params 递归遍历；整串形如 ${node.<id>.output} 的
//   引用替换为被引节点输出值（任意 JSON 值原样嵌入），其余字面量不变。
// - 拓扑执行：按拓扑序逐节点经注入执行缝隙调用；每节点超时与总期
//   限经注入时钟（PluginPlatformClock）竞速；超时分类 timeout，总期
//   限以 deadlineExceeded 级别汇总。竞速盒写法与 PluginPlatformHost
//   的停用竞速同口径：首个胜出者恰一次，迟到输出静默丢弃。
// - 错误策略：缺省 abort——任一节点失败或依赖未成功即停，剩余节点
//   记 skipped、整体失败；continue——失败节点记账，其显式/隐式依
//   靠者传递跳过，独立分支继续。引用目标未成功时按消费者节点策略
//   处置，绝不以空值冒充输出。
// - 非授权不继承：执行入口要求本轮授权命令集（宿主装配侧计算后
//   传入），节点命令不在集内即以 permissionDenied 失败、绝不调用
//   执行缝隙、不以其输出继续下游。
// - 最终输出：以无下游依赖的汇点节点（sink）成功输出组装对象（键为
//   节点 ID，按定义声明序确定）；存在 outputSchema 且全成功时校验，
//   不符记 outputValidation 类失败且不交付组装输出。部分成功时
//   outputSchema 面向完整输出，不对部分组装校验（已在代码中冻结）。
// - 本文件只导入 Foundation 与 PluginSDK，不导入 PlatformServices /
//   ExtensionTransport，不执行工作流定义中的任何代码文本。
// - run(...) 始终以结构化结果返回（含拒绝与取消），不抛错。

import Foundation
import PluginSDK

// MARK: - 竞速盒（与停用竞速盒同口径）

/// 单节点执行与期限睡眠的竞速结果。
private enum WorkflowNodeRaceOutcome: Sendable {
    /// 节点成功完成（携带输出值）。
    case succeeded(JSONValue)
    /// 节点抛错（携带已映射的失败类别与脱敏前摘要文本）。
    case failed(category: WorkflowFailureCategory, summary: String?)
    /// 期限先到达（节点期限或总期限，由调用方按胜出期限裁决）。
    case timedOut
    /// 父任务取消先到达。
    case parentCancelled
}

/// 单节点竞速盒：首个到达者胜出恰一次，其余到达静默丢弃
/// （超时放弃后迟到的节点输出不得再改判结果或喂给下游）。
private final class WorkflowNodeRaceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<WorkflowNodeRaceOutcome, Never>?
    private var outcome: WorkflowNodeRaceOutcome?

    /// 登记等待 continuation；若结果已先到达则立即恢复。
    func setContinuation(
        _ continuation: CheckedContinuation<WorkflowNodeRaceOutcome, Never>
    ) {
        lock.lock()
        if let outcome {
            lock.unlock()
            continuation.resume(returning: outcome)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    /// 首个到达者写入结果并恢复等待者；之后到达者无副作用。
    func resolve(_ newOutcome: WorkflowNodeRaceOutcome) {
        lock.lock()
        guard outcome == nil else {
            lock.unlock()
            return
        }
        outcome = newOutcome
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: newOutcome)
    }
}

// MARK: - 执行器

/// 声明式工作流执行器：无状态值类型，全部依赖注入
/// （节点执行缝隙 + 注入时钟），可安全跨并发域调用。
public struct WorkflowExecutor: Sendable {
    /// 节点执行缝隙（App 接线层实现：单插件激活 + 命令分发）。
    private let nodeExecutor: any WorkflowNodeExecuting
    /// 注入时钟（期限竞速与耗时测得；生产为系统单调时钟适配，
    /// 测试为虚拟时钟适配）。
    private let clock: any PluginPlatformClock

    /// 公开构造。
    public init(
        nodeExecutor: any WorkflowNodeExecuting,
        clock: any PluginPlatformClock
    ) {
        self.nodeExecutor = nodeExecutor
        self.clock = clock
    }

    /// run 执行期累积状态（拓扑循环内串行推进，经 inout 回写执行器助手）。
    private struct RunAccumulator {
        var resultsByID: [String: WorkflowNodeResult] = [:]
        var outputs: [String: JSONValue] = [:]
        var sawFailure = false
        var aborted = false
        var abortCategory: WorkflowFailureCategory?
        var deadlineHit = false
        var parentCancelled = false
    }

    // MARK: 主入口

    /// 执行一次声明式工作流；以结构化结果返回（含预执行拒绝与取消）。
    /// - Parameters:
    ///   - definition: 冻结工作流定义（PluginSDK 强类型模型）。
    ///   - input: 工作流输入值（仅经 inputSchema 校验；节点参数为
    ///     字面量与节点引用，不注入工作流输入——冻结模型无输入引用
    ///     语法）。
    ///   - authorizedCommands: 本轮授权命令集（宿主装配侧按调用方
    ///     声明与宿主授予交集计算后传入）；集外节点以
    ///     permissionDenied 失败且零调用执行缝隙。
    ///   - options: 节点默认期限与总期限（经注入时钟执行）。
    public func run(
        definition: WorkflowDefinition,
        input: JSONValue,
        authorizedCommands: Set<CommandID>,
        options: WorkflowRunOptions = WorkflowRunOptions()
    ) async -> WorkflowRunResult {
        let startMilliseconds = clock.nowMilliseconds

        // 1. 预执行校验（零副作用）：定义全量校验 → 输入校验 → 拓扑。
        let topology = validatedTopology(
            definition: definition, input: input, startMilliseconds: startMilliseconds
        )
        if let rejection = topology.rejection {
            return rejection
        }
        let orderedNodes = topology.orderedNodes
        let depsByID = topology.depsByID

        // 2. 执行状态累积（局部可变状态，run 内串行推进）。
        let overallDeadlineMilliseconds: Int64? = options
            .overallDeadlineMilliseconds
            .map { Self.addingClamped(startMilliseconds, $0) }
        var state = RunAccumulator()

        // 3. 按拓扑序逐节点执行。
        await executeNodesInTopologicalOrder(
            orderedNodes: orderedNodes,
            depsByID: depsByID,
            authorizedCommands: authorizedCommands,
            options: options,
            overallDeadlineMilliseconds: overallDeadlineMilliseconds,
            workflowID: definition.id,
            state: &state
        )

        // 4. 汇总：每节点恰一条记录（按拓扑序交付）。
        let orderedResults = orderedNodes.map { node in
            state.resultsByID[node.id] ?? WorkflowNodeResult(
                nodeID: node.id, status: .skipped, failureCategory: nil,
                durationMilliseconds: 0, summary: nil
            )
        }
        let totalDuration = max(0, clock.nowMilliseconds - startMilliseconds)

        if state.parentCancelled {
            return WorkflowRunResult(
                workflowID: definition.id, status: .cancelled,
                failureCategory: .cancelled, nodeResults: orderedResults,
                output: nil, rejectionIssues: [],
                durationMilliseconds: totalDuration
            )
        }
        if state.deadlineHit {
            return WorkflowRunResult(
                workflowID: definition.id, status: .failed,
                failureCategory: .deadlineExceeded,
                nodeResults: orderedResults,
                output: nil, rejectionIssues: [],
                durationMilliseconds: totalDuration
            )
        }
        if state.aborted {
            return WorkflowRunResult(
                workflowID: definition.id, status: .failed,
                failureCategory: state.abortCategory ?? .businessFailure,
                nodeResults: orderedResults,
                output: nil, rejectionIssues: [],
                durationMilliseconds: totalDuration
            )
        }

        // 5. 正常走完：以汇点成功输出组装最终对象（键按声明序确定）。
        let sinkIDs = Self.sinkNodeIDs(
            of: definition.nodes, depsByID: depsByID
        )
        var sinkObject: [String: JSONValue] = [:]
        for sinkID in sinkIDs {
            if let output = state.outputs[sinkID] {
                sinkObject[sinkID] = output
            }
        }
        guard !sinkObject.isEmpty else {
            // 无汇点成功：整体失败（类别取首个失败节点类别）。
            let firstFailureCategory = orderedResults
                .first(where: { $0.failureCategory != nil })?
                .failureCategory ?? .businessFailure
            return WorkflowRunResult(
                workflowID: definition.id, status: .failed,
                failureCategory: firstFailureCategory,
                nodeResults: orderedResults,
                output: nil, rejectionIssues: [],
                durationMilliseconds: totalDuration
            )
        }
        let assembledOutput = JSONValue.object(sinkObject)
        if state.sawFailure {
            // 部分成功：outputSchema 面向完整输出，不对部分组装校验。
            return WorkflowRunResult(
                workflowID: definition.id, status: .partiallySucceeded,
                failureCategory: nil, nodeResults: orderedResults,
                output: assembledOutput, rejectionIssues: [],
                durationMilliseconds: totalDuration
            )
        }
        if let outputSchema = definition.outputSchema {
            let failures = outputSchema.validate(assembledOutput)
            guard failures.isEmpty else {
                return WorkflowRunResult(
                    workflowID: definition.id, status: .failed,
                    failureCategory: .outputValidation,
                    nodeResults: orderedResults,
                    output: nil, rejectionIssues: [],
                    durationMilliseconds: totalDuration
                )
            }
        }
        return WorkflowRunResult(
            workflowID: definition.id, status: .succeeded,
            failureCategory: nil, nodeResults: orderedResults,
            output: assembledOutput, rejectionIssues: [],
            durationMilliseconds: totalDuration
        )
    }

    /// 预执行校验（步骤 1，抽自 run）：定义全量校验、输入校验与拓扑排序；
    /// 拒绝时返回已构造的拒绝结果（零节点记录），通过时返回拓扑序与依赖图。
    private func validatedTopology(
        definition: WorkflowDefinition,
        input: JSONValue,
        startMilliseconds: Int64
    ) -> (rejection: WorkflowRunResult?, orderedNodes: [WorkflowNode], depsByID: [String: Set<String>]) {
        // 1. 预执行校验（零副作用）：定义全量校验 → 输入校验 → 拓扑。
        let validationIssues = WorkflowValidator.validate(
            json: definition.jsonRepresentation, path: .root
        )
        guard validationIssues.isEmpty else {
            return (rejectedResult(
                definition: definition,
                startMilliseconds: startMilliseconds,
                category: .invalidWorkflow,
                issues: validationIssues.map {
                    WorkflowDiagnosticRedactor.summarize($0.description)
                }
            ), [], [:])
        }
        if let inputSchema = definition.inputSchema {
            let failures = inputSchema.validate(input)
            guard failures.isEmpty else {
                return (rejectedResult(
                    definition: definition,
                    startMilliseconds: startMilliseconds,
                    category: .inputValidation,
                    issues: failures.map {
                        WorkflowDiagnosticRedactor.summarize("\($0)")
                    }
                ), [], [:])
            }
        }
        let depsByID = Self.dependencyMap(of: definition)
        guard let orderedNodes = Self.topologicalOrder(
            definition.nodes, depsByID: depsByID
        ) else {
            return (rejectedResult(
                definition: definition,
                startMilliseconds: startMilliseconds,
                category: .invalidWorkflow,
                issues: ["工作流依赖环（含参数引用边），拒绝执行"]
            ), [], [:])
        }

        return (nil, orderedNodes, depsByID)
    }

    /// 按拓扑序逐节点执行（步骤 3，抽自 run）：门禁、参数映射、竞速执行
    /// 与状态累积全部经 inout 状态回写；语义与原 run 内循环逐字一致。
    private func executeNodesInTopologicalOrder(
        orderedNodes: [WorkflowNode],
        depsByID: [String: Set<String>],
        authorizedCommands: Set<CommandID>,
        options: WorkflowRunOptions,
        overallDeadlineMilliseconds: Int64?,
        workflowID: String,
        state: inout RunAccumulator
    ) async {
        func recordSkipped(
            _ node: WorkflowNode, category: WorkflowFailureCategory?
        ) {
            state.resultsByID[node.id] = WorkflowNodeResult(
                nodeID: node.id, status: .skipped,
                failureCategory: category,
                durationMilliseconds: 0, summary: nil
            )
        }

        // 3. 按拓扑序逐节点执行。
        for (topologicalIndex, node) in orderedNodes.enumerated() {
            if state.parentCancelled || Task.isCancelled {
                state.parentCancelled = true
                recordSkipped(node, category: .cancelled)
                continue
            }
            if state.deadlineHit {
                recordSkipped(node, category: .deadlineExceeded)
                continue
            }
            if state.aborted {
                recordSkipped(node, category: nil)
                continue
            }
            if let overallDeadlineMilliseconds,
                clock.nowMilliseconds >= overallDeadlineMilliseconds {
                state.deadlineHit = true
                recordSkipped(node, category: .deadlineExceeded)
                continue
            }

            // 依赖门禁：显式 dependsOn 与隐式参数引用统一按依赖处置。
            let dependencies = depsByID[node.id] ?? []
            let hasUnsatisfiedDependency = dependencies.contains {
                state.resultsByID[$0]?.status != .succeeded
            }
            if hasUnsatisfiedDependency {
                recordSkipped(node, category: .dependencyUnavailable)
                state.sawFailure = true
                if node.errorPolicy != .continue {
                    state.aborted = true
                    state.abortCategory = .dependencyUnavailable
                }
                continue
            }

            // 授权门禁（非授权不继承）：集外命令零调用执行缝隙。
            guard let commandID = node.command else {
                // 防御：冻结校验器已拒绝缺命令节点，此处为不可达兜底。
                state.resultsByID[node.id] = Self.failedNodeResult(
                    nodeID: node.id, category: .invalidState,
                    summary: "命令节点缺少命令引用",
                    durationMilliseconds: 0
                )
                state.sawFailure = true
                if node.errorPolicy != .continue {
                    state.aborted = true
                    state.abortCategory = .invalidState
                }
                continue
            }
            guard authorizedCommands.contains(commandID) else {
                state.resultsByID[node.id] = Self.failedNodeResult(
                    nodeID: node.id, category: .permissionDenied,
                    summary: "节点 \(node.id) 的命令 \(commandID.rawValue) "
                        + "不在本次授权命令集内，已拒绝调用",
                    durationMilliseconds: 0
                )
                state.sawFailure = true
                if node.errorPolicy != .continue {
                    state.aborted = true
                    state.abortCategory = .permissionDenied
                }
                continue
            }

            // 参数映射、期限计算与节点竞速执行（详见 executedNodeOutcome）。
            let nodeExecution = await executedNodeOutcome(
                node: node,
                commandID: commandID,
                topologicalIndex: topologicalIndex,
                workflowID: workflowID,
                outputs: state.outputs,
                options: options,
                overallDeadlineMilliseconds: overallDeadlineMilliseconds
            )
            let outcome = nodeExecution.outcome
            let durationMilliseconds = nodeExecution.durationMilliseconds
            let overallDeadlineWins = nodeExecution.overallDeadlineWins

            switch outcome {
            case .succeeded(let output):
                state.outputs[node.id] = output
                state.resultsByID[node.id] = WorkflowNodeResult(
                    nodeID: node.id, status: .succeeded,
                    failureCategory: nil,
                    durationMilliseconds: durationMilliseconds,
                    summary: nil
                )
            case .failed(let category, let summary):
                state.resultsByID[node.id] = Self.failedNodeResult(
                    nodeID: node.id, category: category, summary: summary,
                    durationMilliseconds: durationMilliseconds
                )
                state.sawFailure = true
                if node.errorPolicy != .continue {
                    state.aborted = true
                    state.abortCategory = category
                }
            case .timedOut:
                if overallDeadlineWins {
                    state.resultsByID[node.id] = Self.failedNodeResult(
                        nodeID: node.id, category: .deadlineExceeded,
                        summary: "工作流总期限到达，节点 \(node.id) 未在期限内完成",
                        durationMilliseconds: durationMilliseconds
                    )
                    state.deadlineHit = true
                } else {
                    state.resultsByID[node.id] = Self.failedNodeResult(
                        nodeID: node.id, category: .timeout,
                        summary: "节点 \(node.id) 执行超时",
                        durationMilliseconds: durationMilliseconds
                    )
                    state.sawFailure = true
                    if node.errorPolicy != .continue {
                        state.aborted = true
                        state.abortCategory = .timeout
                    }
                }
            case .parentCancelled:
                state.resultsByID[node.id] = WorkflowNodeResult(
                    nodeID: node.id, status: .cancelled,
                    failureCategory: .cancelled,
                    durationMilliseconds: durationMilliseconds,
                    summary: WorkflowDiagnosticRedactor.summarize(
                        "父任务取消，节点 \(node.id) 协作取消"
                    )
                )
                state.parentCancelled = true
            }
        }
    }

    /// 单节点执行准备与竞速（抽自拓扑循环）：参数映射、期限计算、上下文组装
    /// 与带期限竞速执行；返回竞速结果、耗时与总期限是否胜出。
    private func executedNodeOutcome(
        node: WorkflowNode,
        commandID: CommandID,
        topologicalIndex: Int,
        workflowID: String,
        outputs: [String: JSONValue],
        options: WorkflowRunOptions,
        overallDeadlineMilliseconds: Int64?
    ) async -> (outcome: WorkflowNodeRaceOutcome, durationMilliseconds: Int64, overallDeadlineWins: Bool) {
            // 参数映射：依赖已成功，引用替换恒有来源值。
            let mappedParams = Self.mappedParams(node.params, outputs: outputs)

            // 期限计算：节点期限与总期限取较早者为竞速期限；
            // 平局时总期限胜出（整体以 deadlineExceeded 汇总）。
            let nodeStartMilliseconds = clock.nowMilliseconds
            let requestedNodeTimeout: Int64 = node.timeoutMs
                .map { Int64($0) }
                ?? options.defaultNodeTimeoutMilliseconds
            let nodeDeadlineMilliseconds = Self.addingClamped(
                nodeStartMilliseconds, requestedNodeTimeout
            )
            let effectiveDeadlineMilliseconds = overallDeadlineMilliseconds
                .map { min(nodeDeadlineMilliseconds, $0) }
                ?? nodeDeadlineMilliseconds
            let overallDeadlineWins = overallDeadlineMilliseconds
                .map { $0 <= nodeDeadlineMilliseconds } ?? false

            let context = WorkflowNodeExecutionContext(
                workflowID: workflowID,
                nodeID: node.id,
                commandID: commandID,
                topologicalIndex: topologicalIndex,
                remainingOverallMilliseconds: overallDeadlineMilliseconds
                    .map { max(0, $0 - nodeStartMilliseconds) }
            )
            let outcome = await raceExecute(
                commandID: commandID,
                params: mappedParams,
                context: context,
                effectiveDeadlineMilliseconds: effectiveDeadlineMilliseconds
            )
            let durationMilliseconds = max(
                0, clock.nowMilliseconds - nodeStartMilliseconds
            )
        return (outcome, durationMilliseconds, overallDeadlineWins)
    }

    // MARK: - 预执行拒绝结果构造

    /// 构造预执行拒绝结果（零节点记录、零输出、问题清单已脱敏）。
    private func rejectedResult(
        definition: WorkflowDefinition,
        startMilliseconds: Int64,
        category: WorkflowFailureCategory,
        issues: [String]
    ) -> WorkflowRunResult {
        WorkflowRunResult(
            workflowID: definition.id, status: .rejected,
            failureCategory: category, nodeResults: [], output: nil,
            rejectionIssues: issues,
            durationMilliseconds: max(
                0, clock.nowMilliseconds - startMilliseconds
            )
        )
    }

    // MARK: - 节点竞速执行

    /// 单节点竞速执行：执行任务与时钟睡眠任务并发，首个到达胜出；
    /// 胜出后取消另一任务（协作式）。父任务取消时经取消处理器
    /// 先行裁决 parentCancelled 并取消在途执行任务（传播到执行
    /// 缝隙实现方），迟到输出由竞速盒丢弃。
    private func raceExecute(
        commandID: CommandID,
        params: [String: JSONValue],
        context: WorkflowNodeExecutionContext,
        effectiveDeadlineMilliseconds: Int64
    ) async -> WorkflowNodeRaceOutcome {
        let box = WorkflowNodeRaceBox()
        let nodeExecutor = self.nodeExecutor
        let clock = self.clock
        let executionTask = Task.detached {
            do {
                let output = try await nodeExecutor.executeNode(
                    commandID: commandID, params: params, context: context
                )
                box.resolve(.succeeded(output))
            } catch let error as PluginError {
                box.resolve(.failed(
                    category: Self.failureCategory(of: error),
                    summary: error.message
                ))
            } catch is CancellationError {
                box.resolve(.failed(category: .cancelled, summary: nil))
            } catch {
                box.resolve(.failed(
                    category: .businessFailure,
                    summary: "非结构化错误：\(String(describing: type(of: error)))"
                ))
            }
        }
        let sleeperTask = Task.detached {
            await clock.sleep(
                untilMilliseconds: effectiveDeadlineMilliseconds
            )
            box.resolve(.timedOut)
        }
        let outcome = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<WorkflowNodeRaceOutcome, Never>) in
                box.setContinuation(continuation)
            }
        } onCancel: {
            box.resolve(.parentCancelled)
            executionTask.cancel()
            sleeperTask.cancel()
        }
        executionTask.cancel()
        sleeperTask.cancel()
        return outcome
    }

    /// PluginError → 工作流失败类别：平台保留错误按原始值映射，
    /// 应用业务错误与无类别错误归 businessFailure。
    private static func failureCategory(
        of error: PluginError
    ) -> WorkflowFailureCategory {
        if let kind = error.kind,
            let category = WorkflowFailureCategory(rawValue: kind.rawValue) {
            return category
        }
        return .businessFailure
    }

    /// 构造失败节点记录（摘要统一经脱敏口径处理后截断）。
    private static func failedNodeResult(
        nodeID: String,
        category: WorkflowFailureCategory,
        summary: String?,
        durationMilliseconds: Int64
    ) -> WorkflowNodeResult {
        WorkflowNodeResult(
            nodeID: nodeID, status: .failed, failureCategory: category,
            durationMilliseconds: durationMilliseconds,
            summary: summary.map { WorkflowDiagnosticRedactor.summarize($0) }
        )
    }

    // MARK: - 依赖图、拓扑与汇点

    /// 依赖映射：每节点依赖集 = 显式 dependsOn ∪ 参数中的整串引用
    /// 目标（隐式边计入排序与跳过传播）。
    private static func dependencyMap(
        of definition: WorkflowDefinition
    ) -> [String: Set<String>] {
        var map: [String: Set<String>] = [:]
        for node in definition.nodes {
            var dependencies = Set(node.dependsOn)
            for value in node.params.values {
                collectReferences(in: value, into: &dependencies)
            }
            map[node.id] = dependencies
        }
        return map
    }

    /// 递归收集 JSON 值中的整串节点引用目标 ID。
    private static func collectReferences(
        in value: JSONValue, into target: inout Set<String>
    ) {
        switch value {
        case .string(let raw):
            if let referencedID = referencedNodeID(in: raw) {
                target.insert(referencedID)
            }
        case .array(let entries):
            for entry in entries {
                collectReferences(in: entry, into: &target)
            }
        case .object(let entries):
            for entry in entries.values {
                collectReferences(in: entry, into: &target)
            }
        case .null, .bool, .number:
            break
        }
    }

    /// 确定性拓扑序：Kahn 算法，同层就绪节点按定义声明序决胜。
    /// 依赖含未知节点或存在环（含隐式引用边）时返回 nil。
    private static func topologicalOrder(
        _ nodes: [WorkflowNode], depsByID: [String: Set<String>]
    ) -> [WorkflowNode]? {
        let knownIDs = Set(nodes.map(\.id))
        for node in nodes {
            guard let dependencies = depsByID[node.id],
                dependencies.isSubset(of: knownIDs) else {
                return nil
            }
        }
        var ordered: [WorkflowNode] = []
        ordered.reserveCapacity(nodes.count)
        var placed: Set<String> = []
        while ordered.count < nodes.count {
            guard let next = nodes.first(where: { node in
                !placed.contains(node.id)
                    && (depsByID[node.id] ?? []).isSubset(of: placed)
            }) else {
                return nil
            }
            ordered.append(next)
            placed.insert(next.id)
        }
        return ordered
    }

    /// 汇点节点 ID（无任何节点依赖者），按定义声明序确定。
    private static func sinkNodeIDs(
        of nodes: [WorkflowNode], depsByID: [String: Set<String>]
    ) -> [String] {
        let dependedUpon = Set(depsByID.values.flatMap { $0 })
        return nodes.map(\.id).filter { !dependedUpon.contains($0) }
    }

    // MARK: - 参数映射

    /// 参数映射：对 params 逐值递归替换整串节点引用。
    private static func mappedParams(
        _ params: [String: JSONValue], outputs: [String: JSONValue]
    ) -> [String: JSONValue] {
        params.mapValues { mappedValue($0, outputs: outputs) }
    }

    /// 递归映射单个 JSON 值：整串引用替换为被引输出（原样嵌入）；
    /// 其余字面量（含非整串引用形态）原样保留。依赖门禁保证被引
    /// 节点已成功并登记输出，缺失分支为不可达防御（回退原字面量）。
    private static func mappedValue(
        _ value: JSONValue, outputs: [String: JSONValue]
    ) -> JSONValue {
        switch value {
        case .string(let raw):
            guard let referencedID = referencedNodeID(in: raw) else {
                return .string(raw)
            }
            return outputs[referencedID] ?? .string(raw)
        case .array(let entries):
            return .array(entries.map { mappedValue($0, outputs: outputs) })
        case .object(let entries):
            return .object(
                entries.mapValues { mappedValue($0, outputs: outputs) }
            )
        case .null, .bool, .number:
            return value
        }
    }

    /// 整串引用解析：仅当整串形如 ${node.<id>.output} 时返回目标
    /// 节点 ID；其余形态（含前后缀混排）视为字面量返回 nil。
    /// 与冻结校验器 ParameterReferenceWalker 同口径（剥离前后缀）。
    private static func referencedNodeID(in raw: String) -> String? {
        guard raw.hasPrefix("${"), raw.hasSuffix("}") else { return nil }
        let inner = raw.dropFirst(2).dropLast()
        guard inner.hasPrefix("node.") else { return nil }
        let remainder = inner.dropFirst("node.".count)
        guard remainder.hasSuffix(".output") else { return nil }
        let referencedID = String(remainder.dropLast(".output".count))
        return referencedID.isEmpty ? nil : referencedID
    }

    // MARK: - 时钟算术

    /// 基准时间 + 时长（负时长按 0；溢出钳制到 Int64.max 不回绕）。
    private static func addingClamped(_ base: Int64, _ delta: Int64) -> Int64 {
        let clamped = max(0, delta)
        let (result, overflow) = base.addingReportingOverflow(clamped)
        return overflow ? Int64.max : result
    }
}
