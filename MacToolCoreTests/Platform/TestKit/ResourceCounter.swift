//
// ResourceCounter.swift
// MacTool 插件平台 · MacToolPlatformTests · TestKit
//
// 资源计数与泄漏断言（docs/plugin-development.md 第 10 节：每个测试
// 结束断言活跃任务、订阅和租约归零）：
// - 实时增减五类计数：活跃任务、订阅令牌、动态热键令牌、资源租约、
//   打开的临时存储（另含窗口令牌类别，供作用域替身完整记账）；
// - 计数按标识精确登记（Set 语义：重复登记幂等、按标识核销），
//   泄漏报告列出具体残留类别与标识，绝不空放行；
// - inspectLeaks() 返回结构化 LeakReport；assertNoLeaks() 在任意
//   类别未归零时抛 LeakAssertionError；XCTest 辅助直接使测试失败。
//

import Foundation
import XCTest

/// 资源计数类别。
public enum TrackedResourceCategory: String, CaseIterable, Sendable, Hashable {
    /// 活跃任务。
    case task
    /// 订阅令牌（长期监听）。
    case subscription
    /// 动态热键令牌。
    case hotkey
    /// 受管窗口令牌。
    case window
    /// 资源租约。
    case lease
    /// 打开的临时存储。
    case storage

    /// 泄漏报告中的类别显示名。
    public var displayName: String {
        switch self {
        case .task: return "活跃任务"
        case .subscription: return "订阅令牌"
        case .hotkey: return "热键令牌"
        case .window: return "窗口令牌"
        case .lease: return "资源租约"
        case .storage: return "临时存储"
        }
    }
}

/// 泄漏报告：未归零类别的具体残留类型与标识列表。
public struct LeakReport: Sendable, Equatable, CustomStringConvertible {
    /// 单类残留：类别与残留标识（排序）。
    public struct Residual: Sendable, Equatable {
        /// 残留类别。
        public let category: TrackedResourceCategory
        /// 残留标识（排序）。
        public let identifiers: [String]

        /// 残留数量。
        public var count: Int { identifiers.count }

        /// 公开构造。
        public init(category: TrackedResourceCategory, identifiers: [String]) {
            self.category = category
            self.identifiers = identifiers
        }
    }

    /// 全部残留（按类别枚举序）。
    public let residuals: [Residual]

    /// 公开构造。
    public init(residuals: [Residual]) {
        self.residuals = residuals
    }

    /// 是否无任何残留。
    public var isEmpty: Bool { residuals.isEmpty }

    /// 指定类别的残留标识。
    public func identifiers(for category: TrackedResourceCategory) -> [String] {
        residuals.first { $0.category == category }?.identifiers ?? []
    }

    /// 人类可读摘要（用于断言失败信息）。
    public var summary: String {
        residuals.map { residual in
            "\(residual.category.displayName) ×\(residual.count)："
                + "[\(residual.identifiers.joined(separator: ", "))]"
        }.joined(separator: "；")
    }

    public var description: String { isEmpty ? "无泄漏" : summary }
}

/// 泄漏断言错误：携带具体残留报告。
public struct LeakAssertionError: Error, CustomStringConvertible {
    /// 残留报告。
    public let report: LeakReport

    /// 公开构造。
    public init(report: LeakReport) {
        self.report = report
    }

    public var description: String { "泄漏断言失败：\(report.summary)" }
}

/// 资源计数器：五类（+窗口）活跃资源的实时记账与泄漏断言。
/// 全部状态由内部互斥锁保护，可从任意并发域调用。
public final class ResourceCounter: @unchecked Sendable, CustomStringConvertible {
    private let lock = NSLock()
    private var buckets: [TrackedResourceCategory: Set<String>] = [:]

    /// 公开构造。
    public init() {}

    /// 登记活跃资源；同一标识重复登记幂等。
    public func acquire(_ category: TrackedResourceCategory, identifier: String) {
        let lockGuard1 = LockGuardBox(lock)
        buckets[category, default: []].insert(identifier)
    }

    /// 核销活跃资源；返回是否确实移除了登记（重复核销返回 false）。
    @discardableResult
    public func release(_ category: TrackedResourceCategory, identifier: String) -> Bool {
        let lockGuard2 = LockGuardBox(lock)
        guard var identifiers = buckets[category],
            identifiers.remove(identifier) != nil else {
            return false
        }
        buckets[category] = identifiers
        return true
    }

    /// 指定类别的活跃数量。
    public func activeCount(_ category: TrackedResourceCategory) -> Int {
        let lockGuard3 = LockGuardBox(lock)
        return buckets[category]?.count ?? 0
    }

    /// 指定类别的活跃标识集合。
    public func activeIdentifiers(_ category: TrackedResourceCategory) -> Set<String> {
        let lockGuard4 = LockGuardBox(lock)
        return buckets[category] ?? []
    }

    /// 全部类别活跃总数。
    public var totalActiveCount: Int {
        let lockGuard5 = LockGuardBox(lock)
        return buckets.values.reduce(0) { $0 + $1.count }
    }

    /// 检查泄漏：返回未归零类别与具体残留标识的结构化报告。
    public func inspectLeaks() -> LeakReport {
        let lockGuard6 = LockGuardBox(lock)
        let residuals = TrackedResourceCategory.allCases.compactMap { category -> LeakReport.Residual? in
            guard let identifiers = buckets[category], !identifiers.isEmpty else {
                return nil
            }
            return LeakReport.Residual(category: category, identifiers: identifiers.sorted())
        }
        return LeakReport(residuals: residuals)
    }

    /// 泄漏断言：任意类别未归零即抛 `LeakAssertionError`（含具体残留）。
    public func assertNoLeaks() throws {
        let report = inspectLeaks()
        guard report.isEmpty else {
            throw LeakAssertionError(report: report)
        }
    }

    /// 清空全部计数（测试间复用）。
    public func reset() {
        let lockGuard7 = LockGuardBox(lock)
        buckets.removeAll()
    }

    public var description: String { inspectLeaks().description }
}

// MARK: - XCTest 辅助

extension XCTestCase {
    /// XCTest 泄漏断言辅助：任意类别未归零时使当前测试失败，
    /// 失败信息列出具体残留类别与标识。
    public func assertNoLeaks(
        _ counter: ResourceCounter,
        _ message: String = "",
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        do {
            try counter.assertNoLeaks()
        } catch let error as LeakAssertionError {
            let prefix = message.isEmpty ? "" : "（\(message)）"
            XCTFail("\(error)\(prefix)", file: file, line: line)
        } catch {
            XCTFail("泄漏断言失败：\(error)", file: file, line: line)
        }
    }
}

/// 作用域锁守卫：绑定生命周期结束（作用域退出/提前返回）时自动解锁，
/// 替代 async 上下文里不可用的 NSLock.lock() + defer unlock 组合。
final class LockGuardBox {
    private let lock: NSLocking

    init(_ lock: NSLocking) {
        self.lock = lock
        lock.lock()
    }

    deinit { lock.unlock() }
}
