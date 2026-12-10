//
// ComplianceRunner.swift
// MacTool 插件平台 · MacToolPluginTool（应用层组装面，不导入 AppKit/SwiftUI）
//
// T38 合规测试运行器引擎（单一事实源）：
// - 与执行器无关的合规场景清单：命令回显/变换、权限否定（期望
//   结构化 permissionDenied）、流式（分块按序交付且 lastSeq 一致，
//   慢消费者不丢块）、资源（T24 create→write→seal→read 往返与
//   篡改拒绝）、超时（挂起处理器在期限内被判定超时/取消）；
// - 每场景声明期望谓词，断言引擎产出统一结果（场景 ID、通过/
//   失败、失败分类枚举：断言不符、超时、权限类、流式类、资源类、
//   协议类、进程类，含注入时钟耗时）；
// - 双执行器逐场景一致性：成功值逐字相等（规范 JSON 比对）、负例
//   分类集合一致视为一致；任一失败或不一致即报告失败并使 CLI
//   非零退出（退出码语义见 ComplianceReport.exitCode）；
// - 报告只记录结果摘要（输出摘要哈希与字节数、分类与耗时），
//   绝不把正文样例写入报告；超时期限经注入时钟缝隙判定（生产为
//   系统单调时钟，测试为假时钟立即推进）。
// swiftlint:disable force_try
// 理由：合规场景夹具标识均为已核对常量字面量，构造失败属编程错误。

import CoreTypes
import Foundation
import PluginKernel
import PluginSDK

// MARK: - 测试模式与失败分类

/// `test --mode` 取值（缺省 all）。
public enum ComplianceTestMode: String, Sendable, CaseIterable {
    /// 仅进程内原生执行器。
    case native
    /// 仅外部执行器（子进程生产装配 / 内存通道测试装配）。
    case external
    /// 双执行器同语义比对。
    case all
}

/// 失败分类枚举（报告与退出码判定共用）。
public enum ComplianceFailureCategory: String, Sendable, Equatable, CaseIterable {
    /// 期望值不符（成功值错误或负例形态不符的断言类失败）。
    case assertionMismatch
    /// 超时判定不符（未在期限内判定超时/取消，或超时场景误成功）。
    case timeout
    /// 权限类：期望 permissionDenied 却未得到该类别。
    case permission
    /// 流式类：分块序列、lastSeq 或交付完整性不符。
    case stream
    /// 资源类：往返不一致或篡改未被拒绝。
    case resource
    /// 协议类：应答形态非法、会话错误等无法归入其他类别的失败。
    case protocolCategory = "protocol"
    /// 进程类：子进程启动/回收等进程层失败。
    case process
}

// MARK: - 注入时钟缝隙

/// 运行器时钟缝隙：读数与睡眠均可注入（生产系统单调；测试假时钟
/// 立即推进，绝不真实等待）。睡眠被任务取消时抛 CancellationError。
public protocol ComplianceClock: Sendable {
    /// 当前单调毫秒读数。
    func nowMilliseconds() -> Int64
    /// 睡眠指定毫秒；任务取消时确定性提前结束（抛 CancellationError）。
    func sleep(milliseconds: Int64) async throws
}

/// 生产系统单调时钟：读数取自 DispatchTime 单调源，睡眠经
/// Task.sleep（仅生产 CLI 路径使用；测试一律注入假时钟）。
public struct ComplianceSystemClock: ComplianceClock {
    public init() {}

    public func nowMilliseconds() -> Int64 {
        Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000)
    }

    public func sleep(milliseconds: Int64) async throws {
        guard milliseconds > 0 else { return }
        try await Task.sleep(nanoseconds: UInt64(milliseconds) * 1_000_000)
    }
}

// MARK: - 观察结果（执行器无关）

/// 单场景的原始观察结果：执行器只报告事实，判定由引擎完成。
public enum ComplianceObserved: Sendable, Equatable {
    /// 成功：输出 JSON、收到的流分块序列与宿主侧 lastSeq（如适用）。
    case success(value: JSONValue, chunks: [String], lastSeq: Int64?)
    /// 失败：结构化错误类别（如有）与可选分类提示（进程层失败用）。
    case failure(kind: PlatformErrorKind?, hint: ComplianceFailureCategory?)

    /// 失败分类提示便捷构造（无提示）。
    public static func failure(kind: PlatformErrorKind?) -> ComplianceObserved {
        .failure(kind: kind, hint: nil)
    }
}

// MARK: - 场景清单

/// 合规场景类别（驱动期望谓词与执行器特殊路径选择）。
public enum ComplianceScenarioKind: String, Sendable, CaseIterable {
    /// 命令回显/变换。
    case echo
    /// 权限否定。
    case denied
    /// 流式分块。
    case stream
    /// 资源往返与篡改拒绝。
    case resource
    /// 超时判定。
    case timeout
}

/// 与执行器无关的合规场景定义（输入、各执行器共用）。
public struct ComplianceScenario: Sendable {
    /// 场景 ID（报告主键）。
    public let id: String
    /// 场景类别。
    public let kind: ComplianceScenarioKind
    /// 命令 ID（夹具命令面）。
    public let commandID: CommandID
    /// 命令输入（JSONValue 形态）。
    public let input: JSONValue
    /// 本场景总预算毫秒（超时判定与路由期限共用）。
    public let budgetMilliseconds: Int64
    /// 流式场景期望分块序列（其他场景为空）。
    public let expectedChunks: [String]

    public init(
        id: String,
        kind: ComplianceScenarioKind,
        commandID: CommandID,
        input: JSONValue,
        budgetMilliseconds: Int64 = 30_000,
        expectedChunks: [String] = []
    ) {
        self.id = id
        self.kind = kind
        self.commandID = commandID
        self.input = input
        self.budgetMilliseconds = budgetMilliseconds
        self.expectedChunks = expectedChunks
    }

    /// 默认合规场景清单（顺序：回显、权限、流式、资源、超时）。
    public static var all: [ComplianceScenario] {
        // 夹具常量均已在清单校验范围内构造；失败属编程错误。
        try! makeAll()
    }

    public static func makeAll() throws -> [ComplianceScenario] {
        let chunks = ["alpha-01", "bravo-02", "charlie-03", "delta-04"]
        return [
            ComplianceScenario(
                id: "echo-transform",
                kind: .echo,
                commandID: try CommandID(ComplianceFixtureIDs.echoCommandIDRaw),
                input: .object([
                    "text": .string("compliance"),
                    "suffix": .string("-ok")
                ])
            ),
            ComplianceScenario(
                id: "permission-denied",
                kind: .denied,
                commandID: try CommandID(ComplianceFixtureIDs.deniedCommandIDRaw),
                input: .object(["text": .string("compliance-denied-case")])
            ),
            ComplianceScenario(
                id: "stream-ordered-backpressure",
                kind: .stream,
                commandID: try CommandID(ComplianceFixtureIDs.streamCommandIDRaw),
                input: .object([
                    "streamID": .string(ComplianceFixtureIDs.streamIDRaw),
                    "chunks": .array(chunks.map { .string($0) })
                ]),
                expectedChunks: chunks
            ),
            ComplianceScenario(
                id: "resource-roundtrip-tamper",
                kind: .resource,
                commandID: try CommandID(ComplianceFixtureIDs.resourceCommandIDRaw),
                input: .object([
                    "content": .string(ComplianceFixtureDomain.resourceContent),
                    "tamper": .bool(true)
                ])
            ),
            ComplianceScenario(
                id: "timeout-hang-cancelled",
                kind: .timeout,
                commandID: try CommandID(ComplianceFixtureIDs.hangCommandIDRaw),
                input: .object(["label": .string("compliance-hang")]),
                budgetMilliseconds: 1_000
            )
        ]
    }
}

// MARK: - 执行器协议

/// 合规执行器：以同一场景语义执行并返回原始观察（判定在引擎）。
@MainActor
public protocol ComplianceExecutor: AnyObject, Sendable {
    /// 执行器名（报告键：native / external）。
    var executorName: String { get }
    /// 准备（启用意图等）；场景执行前调用恰一次。
    func prepare() async throws
    /// 执行单场景并返回原始观察；自身不抛错（失败编码进观察）。
    func run(scenario: ComplianceScenario) async -> ComplianceObserved
    /// 收尾（停用、通道与进程回收）；幂等。
    func shutdown() async
}

extension ComplianceExecutor {
    /// 缺省准备：无操作（具体执行器按需覆盖）。
    public func prepare() async throws {}

    /// 缺省收尾：无操作（具体执行器按需覆盖）。
    public func shutdown() async {}
}

// MARK: - 规范 JSON（逐字比对与摘要共用）

/// 规范 JSON 编码：对象键排序后递归编码（双执行器逐字相等判定与
/// 报告摘要哈希共用；报告绝不写入原始正文）。
public enum ComplianceCanonicalJSON {
    /// 返回规范字符串表示。
    public static func encode(_ value: JSONValue) -> String {
        switch value {
        case .null:
            return "null"
        case .bool(let flag):
            return flag ? "true" : "false"
        case .number(let number):
            return encodeNumber(number)
        case .string(let text):
            return encodeString(text)
        case .array(let elements):
            return "[" + elements.map { encode($0) }.joined(separator: ",") + "]"
        case .object(let object):
            let keys = object.keys.sorted()
            let body = keys.map { key in
                encodeString(key) + ":" + encode(object[key] ?? .null)
            }.joined(separator: ",")
            return "{" + body + "}"
        }
    }

    private static func encodeNumber(_ number: JSONNumber) -> String {
        if let intValue = number.intValue {
            return String(intValue)
        }
        return String(number.doubleValue)
    }

    private static func encodeString(_ text: String) -> String {
        var result = "\""
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x22:
                result += "\\\""
            case 0x5C:
                result += "\\\\"
            case 0x0A:
                result += "\\n"
            case 0x0D:
                result += "\\r"
            case 0x09:
                result += "\\t"
            default:
                if scalar.value < 0x20 {
                    result += String(format: "\\u%04x", scalar.value)
                } else {
                    result.unicodeScalars.append(scalar)
                }
            }
        }
        result += "\""
        return result
    }
}

// MARK: - 逐场景判定

/// 单执行器在单场景的结果（引擎判定后）。
public struct ComplianceExecutorOutcome: Sendable, Equatable {
    /// 执行器名。
    public let executorName: String
    /// 是否通过本场景谓词。
    public let passed: Bool
    /// 失败分类（通过时为 nil）。
    public let category: ComplianceFailureCategory?
    /// 注入时钟耗时毫秒。
    public let elapsedMilliseconds: Int64
    /// 原始观察（报告序列化时只取摘要）。
    public let observed: ComplianceObserved

    public init(
        executorName: String,
        passed: Bool,
        category: ComplianceFailureCategory?,
        elapsedMilliseconds: Int64,
        observed: ComplianceObserved
    ) {
        self.executorName = executorName
        self.passed = passed
        self.category = category
        self.elapsedMilliseconds = elapsedMilliseconds
        self.observed = observed
    }
}

/// 逐场景结果：各执行器判定 + 双执行器一致性。
public struct ComplianceScenarioResult: Sendable, Equatable {
    /// 场景 ID。
    public let scenarioID: String
    /// 各执行器结果（按执行器注入顺序）。
    public let executorOutcomes: [ComplianceExecutorOutcome]
    /// 双执行器是否一致（单执行器恒 true）。
    public let consistent: Bool

    public init(
        scenarioID: String,
        executorOutcomes: [ComplianceExecutorOutcome],
        consistent: Bool
    ) {
        self.scenarioID = scenarioID
        self.executorOutcomes = executorOutcomes
        self.consistent = consistent
    }

    /// 本场景整体通过（全部执行器通过且一致）。
    public var passed: Bool {
        consistent && executorOutcomes.allSatisfy { $0.passed }
    }
}

// MARK: - 断言引擎

/// 合规断言引擎：场景期望谓词、失败分类与双执行器一致性判定。
public enum ComplianceEngine {
    /// 判定单场景观察是否通过；返回（通过，失败分类）。
    public static func evaluate(
        scenario: ComplianceScenario, observed: ComplianceObserved
    ) -> (passed: Bool, category: ComplianceFailureCategory?) {
        switch scenario.kind {
        case .echo:
            return evaluateEcho(scenario: scenario, observed: observed)
        case .denied:
            return evaluateDenied(scenario: scenario, observed: observed)
        case .stream:
            return evaluateStream(scenario: scenario, observed: observed)
        case .resource:
            return evaluateResource(scenario: scenario, observed: observed)
        case .timeout:
            return evaluateTimeout(scenario: scenario, observed: observed)
        }
    }

    /// 双执行器一致性：成功值逐字相等（规范 JSON 与流摘要一并比对）；
    /// 负例以分类集合一致视为一致。
    public static func isConsistent(
        scenario: ComplianceScenario,
        outcomes: [ComplianceExecutorOutcome]
    ) -> Bool {
        guard outcomes.count > 1 else { return true }
        let first = outcomes[0]
        for other in outcomes.dropFirst()
        where !observationsConsistent(scenario: scenario, lhs: first, rhs: other) {
            return false
        }
        return true
    }

    private static func observationsConsistent(
        scenario: ComplianceScenario,
        lhs: ComplianceExecutorOutcome,
        rhs: ComplianceExecutorOutcome
    ) -> Bool {
        switch (lhs.observed, rhs.observed) {
        case (.success(let leftValue, let leftChunks, let leftLastSeq),
              .success(let rightValue, let rightChunks, let rightLastSeq)):
            _ = scenario
            return ComplianceCanonicalJSON.encode(leftValue)
                == ComplianceCanonicalJSON.encode(rightValue)
                && leftChunks == rightChunks
                && leftLastSeq == rightLastSeq
        case let (.failure(_, lhsHint), .failure(_, rhsHint)):
            // 负例：分类一致视为一致（提示或引擎分类取其一比对）。
            let leftCategory = lhsHint ?? lhs.category
            let rightCategory = rhsHint ?? rhs.category
            return leftCategory == rightCategory
        default:
            return false
        }
    }

    // MARK: 逐场景谓词

    private static func evaluateEcho(
        scenario: ComplianceScenario, observed: ComplianceObserved
    ) -> (passed: Bool, category: ComplianceFailureCategory?) {
        switch observed {
        case .success(let value, _, _):
            let expected = expectedEchoOutput(scenario: scenario)
            if ComplianceCanonicalJSON.encode(value)
                == ComplianceCanonicalJSON.encode(expected) {
                return (true, nil)
            }
            return (false, .assertionMismatch)
        case .failure(let kind, let hint):
            return (false, categoryForEchoFailure(kind: kind, hint: hint))
        }
    }

    private static func evaluateDenied(
        scenario: ComplianceScenario, observed: ComplianceObserved
    ) -> (passed: Bool, category: ComplianceFailureCategory?) {
        _ = scenario
        switch observed {
        case .success:
            return (false, .permission)
        case .failure(let kind, let hint):
            if hint == .process { return (false, .process) }
            if kind == .permissionDenied { return (true, nil) }
            return (false, .permission)
        }
    }

    private static func evaluateStream(
        scenario: ComplianceScenario, observed: ComplianceObserved
    ) -> (passed: Bool, category: ComplianceFailureCategory?) {
        switch observed {
        case .success(let value, let chunks, let lastSeq):
            let expectedLastSeq = Int64(scenario.expectedChunks.count)
            let outputMatches = streamOutputMatches(
                value: value, scenario: scenario, expectedLastSeq: expectedLastSeq
            )
            if outputMatches && chunks == scenario.expectedChunks
                && lastSeq == expectedLastSeq {
                return (true, nil)
            }
            return (false, .stream)
        case .failure(_, let hint):
            if hint == .process { return (false, .process) }
            return (false, .stream)
        }
    }

    private static func evaluateResource(
        scenario: ComplianceScenario, observed: ComplianceObserved
    ) -> (passed: Bool, category: ComplianceFailureCategory?) {
        switch observed {
        case .success(let value, _, _):
            if resourceOutputMatches(value: value, scenario: scenario) {
                return (true, nil)
            }
            return (false, .resource)
        case .failure(_, let hint):
            if hint == .process { return (false, .process) }
            return (false, .resource)
        }
    }

    private static func evaluateTimeout(
        scenario: ComplianceScenario, observed: ComplianceObserved
    ) -> (passed: Bool, category: ComplianceFailureCategory?) {
        _ = scenario
        switch observed {
        case .success:
            return (false, .timeout)
        case .failure(let kind, let hint):
            if hint == .process { return (false, .process) }
            if kind == .deadlineExceeded || kind == .cancelled {
                return (true, nil)
            }
            return (false, .timeout)
        }
    }

    // MARK: 期望值计算（夹具领域单一事实源复用）

    private static func expectedEchoOutput(scenario: ComplianceScenario) -> JSONValue {
        let text = scenario.input.objectValueText("text") ?? ""
        let suffix = scenario.input.objectValueText("suffix")
        let transformed = ComplianceFixtureDomain.echoTransform(text, suffix: suffix)
        return .object([
            "text": .string(transformed.text),
            "changed": .bool(transformed.changed)
        ])
    }

    private static func streamOutputMatches(
        value: JSONValue, scenario: ComplianceScenario, expectedLastSeq: Int64
    ) -> Bool {
        guard let streamID = value.objectValueText("streamID"),
            streamID == ComplianceFixtureIDs.streamIDRaw,
            let chunkCount = value.objectValueInt("chunkCount"),
            chunkCount == Int64(scenario.expectedChunks.count),
            let lastSeq = value.objectValueInt("lastSeq"),
            lastSeq == expectedLastSeq
        else { return false }
        return true
    }

    private static func resourceOutputMatches(
        value: JSONValue, scenario: ComplianceScenario
    ) -> Bool {
        guard let content = scenario.input.objectValueText("content"),
            let tamper = scenario.input.objectValueBool("tamper"),
            tamper,
            let roundtrip = value.objectValueText("roundtrip"),
            roundtrip == content,
            let tamperRejected = value.objectValueBool("tamperRejected"),
            tamperRejected,
            let byteLength = value.objectValueInt("byteLength"),
            byteLength == Int64(content.utf8.count),
            let sha256 = value.objectValueText("sha256"),
            sha256 == ResourceObjectStore.sha256Hex(Data(content.utf8))
        else { return false }
        return true
    }

    private static func categoryForEchoFailure(
        kind: PlatformErrorKind?, hint: ComplianceFailureCategory?
    ) -> ComplianceFailureCategory {
        if let hint { return hint }
        switch kind {
        case .permissionDenied:
            return .permission
        case .deadlineExceeded, .cancelled:
            return .timeout
        case nil:
            return .protocolCategory
        default:
            return .assertionMismatch
        }
    }
}

private extension JSONValue {
    /// 对象字符串字段读取（缺失/类型不符返回 nil）。
    func objectValueText(_ key: String) -> String? {
        guard case .object(let object) = self,
            case .string(let text)? = object[key]
        else { return nil }
        return text
    }

    /// 对象整数型字段读取。
    func objectValueInt(_ key: String) -> Int64? {
        guard case .object(let object) = self,
            case .number(let number)? = object[key]
        else { return nil }
        return number.intValue
    }

    /// 对象布尔字段读取。
    func objectValueBool(_ key: String) -> Bool? {
        guard case .object(let object) = self,
            case .bool(let flag)? = object[key]
        else { return nil }
        return flag
    }
}

// MARK: - 报告

/// 合规运行报告：文本摘要 + 结构化 JSONValue（只含摘要信息）。
public struct ComplianceReport: Sendable {
    /// 运行模式。
    public let mode: ComplianceTestMode
    /// 逐场景结果。
    public let scenarioResults: [ComplianceScenarioResult]

    public init(mode: ComplianceTestMode, scenarioResults: [ComplianceScenarioResult]) {
        self.mode = mode
        self.scenarioResults = scenarioResults
    }

    /// 是否全部通过（全部场景通过且双执行器一致）。
    public var passed: Bool {
        scenarioResults.allSatisfy { $0.passed }
    }

    /// 已通过场景数。
    public var passedCount: Int {
        scenarioResults.filter { $0.passed }.count
    }

    /// 退出码语义：全通过 0，任一失败 1。
    public var exitCode: Int32 { passed ? 0 : 1 }

    /// 结构化报告（JSONValue 形态；不含任何正文样例原文）。
    public var jsonValue: JSONValue {
        let scenarios = scenarioResults.map { result -> JSONValue in
            let executors = result.executorOutcomes.map { outcome -> JSONValue in
                var object: [String: JSONValue] = [
                    "executor": .string(outcome.executorName),
                    "passed": .bool(outcome.passed),
                    "elapsedMs": .number(.int(outcome.elapsedMilliseconds))
                ]
                if let category = outcome.category {
                    object["category"] = .string(category.rawValue)
                }
                if case .success(let value, let chunks, let lastSeq) = outcome.observed {
                    let canonical = ComplianceCanonicalJSON.encode(value)
                    object["outputSHA256"] = .string(
                        ResourceObjectStore.sha256Hex(Data(canonical.utf8))
                    )
                    object["outputByteLength"] = .number(.int(Int64(canonical.utf8.count)))
                    if !chunks.isEmpty || lastSeq != nil {
                        object["streamChunkCount"] = .number(.int(Int64(chunks.count)))
                    }
                    if let lastSeq {
                        object["streamLastSeq"] = .number(.int(lastSeq))
                    }
                }
                return .object(object)
            }
            return .object([
                "id": .string(result.scenarioID),
                "passed": .bool(result.passed),
                "consistent": .bool(result.consistent),
                "executors": .array(executors)
            ])
        }
        return .object([
            "tool": .string("mactool-plugin-compliance"),
            "mode": .string(mode.rawValue),
            "passed": .bool(passed),
            "exitCode": .number(.int(Int64(exitCode))),
            "scenarioCount": .number(.int(Int64(scenarioResults.count))),
            "passedCount": .number(.int(Int64(passedCount))),
            "scenarios": .array(scenarios)
        ])
    }

    /// 文本摘要（每行一场景摘要 + 总览行；无正文）。
    public var textSummary: String {
        var lines = [
            "compliance: mode=\(mode.rawValue) passed=\(passedCount)/\(scenarioResults.count) "
                + "result=\(passed ? "PASS" : "FAIL")"
        ]
        for result in scenarioResults {
            let perExecutor = result.executorOutcomes.map { outcome -> String in
                let status = outcome.passed ? "PASS" : "FAIL"
                let category = outcome.category.map { " category=\($0.rawValue)" } ?? ""
                return "\(outcome.executorName):\(status)\(category) "
                    + "elapsedMs=\(outcome.elapsedMilliseconds)"
            }.joined(separator: " ")
            lines.append(
                "  \(result.scenarioID) consistent=\(result.consistent) \(perExecutor)"
            )
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - 运行器

/// 合规测试运行器：注入时钟与执行器集合，顺序执行全部场景并判定。
@MainActor
public final class ComplianceRunner {
    /// 执行模式（报告标注）。
    public let mode: ComplianceTestMode
    /// 场景清单。
    public let scenarios: [ComplianceScenario]

    private let executors: [any ComplianceExecutor]
    private let clock: any ComplianceClock

    public init(
        mode: ComplianceTestMode,
        executors: [any ComplianceExecutor],
        clock: any ComplianceClock,
        scenarios: [ComplianceScenario] = ComplianceScenario.all
    ) {
        self.mode = mode
        self.executors = executors
        self.clock = clock
        self.scenarios = scenarios
    }

    /// 执行全部场景并产出报告（执行器准备/收尾在内部管理）。
    public func run() async -> ComplianceReport {
        for executor in executors {
            do {
                try await executor.prepare()
            } catch {
                // 准备失败：全部场景编码为进程类失败观察，不中断判定流程。
                let results = scenarios.map { scenario -> ComplianceScenarioResult in
                    let outcome = ComplianceExecutorOutcome(
                        executorName: executor.executorName,
                        passed: false,
                        category: .process,
                        elapsedMilliseconds: 0,
                        observed: .failure(kind: nil, hint: .process)
                    )
                    return ComplianceScenarioResult(
                        scenarioID: scenario.id,
                        executorOutcomes: [outcome],
                        consistent: true
                    )
                }
                return ComplianceReport(mode: mode, scenarioResults: results)
            }
        }
        var results: [ComplianceScenarioResult] = []
        results.reserveCapacity(scenarios.count)
        for scenario in scenarios {
            var outcomes: [ComplianceExecutorOutcome] = []
            outcomes.reserveCapacity(executors.count)
            for executor in executors {
                let startedAt = clock.nowMilliseconds()
                let observed = await executor.run(scenario: scenario)
                let elapsed = max(0, clock.nowMilliseconds() - startedAt)
                let verdict = ComplianceEngine.evaluate(
                    scenario: scenario, observed: observed
                )
                outcomes.append(ComplianceExecutorOutcome(
                    executorName: executor.executorName,
                    passed: verdict.passed,
                    category: verdict.passed ? nil : (verdict.category ?? .assertionMismatch),
                    elapsedMilliseconds: elapsed,
                    observed: observed
                ))
            }
            let consistent = ComplianceEngine.isConsistent(
                scenario: scenario, outcomes: outcomes
            )
            results.append(ComplianceScenarioResult(
                scenarioID: scenario.id,
                executorOutcomes: outcomes,
                consistent: consistent
            ))
        }
        for executor in executors { await executor.shutdown() }
        return ComplianceReport(mode: mode, scenarioResults: results)
    }
}

// swiftlint:enable force_try
