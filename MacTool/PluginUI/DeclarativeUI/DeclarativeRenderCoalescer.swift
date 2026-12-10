//
// DeclarativeRenderCoalescer.swift
// MacTool 插件平台 · PluginUI 模块 · DeclarativeUI
//
// 流式渲染有界合并器（T41）：组件树更新经本合并器提交——
// - 渲染端慢时仅保留最新快照，中间快照合并丢弃且计数可观测；
// - flush 语义确定性：测试以手动 flush 驱动，不依赖真实等待；
// - 合并器不阻塞提交方（仅一次有界临界区赋值）、不产生队列：
//   任意时刻至多持有一份待渲染快照；
// - 本文件只导入 Foundation（纯逻辑），不依赖渲染层类型。
//

import Foundation
import PluginSDK

/// 流式渲染合并器：保留最新待渲染快照，计数可观测。
/// 不变式：submittedCount == renderedCount + droppedCount + (hasPending ? 1 : 0)。
public final class DeclarativeRenderCoalescer: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: DeclarativeComponent?
    private var submittedCountStorage = 0
    private var renderedCountStorage = 0
    private var droppedCountStorage = 0

    /// 公开构造（空合并器）。
    public init() {}

    /// 已提交快照总数。
    public var submittedCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return submittedCountStorage
    }

    /// 已渲染（经 flush 取走）快照数。
    public var renderedCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return renderedCountStorage
    }

    /// 被合并丢弃的中间快照数。
    public var droppedCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return droppedCountStorage
    }

    /// 是否有一份待渲染快照。
    public var hasPending: Bool {
        lock.lock()
        defer { lock.unlock() }
        return pending != nil
    }

    /// 提交一份新快照：已有待渲染快照时丢弃旧者并计数（最新胜出）。
    /// 非阻塞：仅有界临界区内的单次赋值，无队列堆积。
    public func submit(_ component: DeclarativeComponent) {
        lock.lock()
        defer { lock.unlock() }
        submittedCountStorage += 1
        if pending != nil {
            droppedCountStorage += 1
        }
        pending = component
    }

    /// 取走待渲染快照并渲染计数；无待渲染时返回 nil 且不计数。
    @discardableResult
    public func flush() -> DeclarativeComponent? {
        lock.lock()
        defer { lock.unlock() }
        guard let component = pending else { return nil }
        pending = nil
        renderedCountStorage += 1
        return component
    }
}
