//
// ClipboardCapabilityHandler.swift
// MacTool 插件平台 · PlatformServices 模块 · Capabilities
//
// clipboard.read / clipboard.write 标准能力后端（design 第 4 节）：
// - 经可注入 ClipboardPasteboardAdapter 访问剪贴板：生产实现包裹
//   NSPasteboard.general，测试使用内存替身（无真实剪贴板污染、零弹窗）；
// - write 支持 text、PNG imageBase64、concealed 标记（同时写入
//   org.nspasteboard.ConcealedType 与 org.nspasteboard.TransientType，
//   使密码管理器类工具不记录该条目）、ttlSeconds 延时清理（仅当剪贴板
//   变更计数仍为本次写入值时才清除，不覆盖其后用户的新复制）与可选
//   pasteToFrontmost 钩子（由宿主装配真实粘贴，处理器只发钩子信号）；
// - 身份只取 PlatformCapabilityContext，绝不信任输入自报字段。
//

import AppKit
import Foundation
import PluginSDK

// MARK: - 剪贴板适配缝隙

/// 剪贴板快照：文本、PNG 数据、变更计数与本次写入的类型声明。
public struct ClipboardPasteboardSnapshot: Sendable, Hashable {
    /// 纯文本内容（无文本时为 nil）。
    public let text: String?
    /// PNG 图像字节（无图像时为 nil）。
    public let pngData: Data?
    /// 系统剪贴板变更计数（每次写入后递增）。
    public let changeCount: Int64
    /// 当前条目是否带 concealed/transient 标记。
    public let concealed: Bool
    /// 当前条目声明的类型标识列表（诊断与测试断言用）。
    public let declaredTypes: [String]

    /// 公开构造。
    public init(
        text: String?, pngData: Data?, changeCount: Int64,
        concealed: Bool, declaredTypes: [String]
    ) {
        self.text = text
        self.pngData = pngData
        self.changeCount = changeCount
        self.concealed = concealed
        self.declaredTypes = declaredTypes
    }
}

/// 剪贴板访问适配：生产实现为 NSPasteboard，测试使用内存替身。
public protocol ClipboardPasteboardAdapter: Sendable {
    /// 读取当前快照（文本/图像/变更计数原子组合）。
    func snapshot() -> ClipboardPasteboardSnapshot

    /// 整表替换写入；返回写入后的变更计数。
    func write(text: String?, pngData: Data?, concealed: Bool) -> Int64

    /// TTL 清理：仅当变更计数仍等于 `changeCount` 时清除并返回 true，
    /// 避免覆盖写入之后用户的新复制内容。
    @discardableResult
    func clearIfUnchanged(since changeCount: Int64) -> Bool
}

/// TTL 调度闭包：生产实现为 DispatchQueue 延时；测试注入手册调度器确定性驱动。
public typealias ClipboardTTLScheduler =
    @Sendable (TimeInterval, @escaping @Sendable () -> Void) -> Void

// MARK: - 生产适配（NSPasteboard）

/// 真实 NSPasteboard.general 适配器；所有访问串行到主线程执行。
public final class NSPasteboardClipboardAdapter: ClipboardPasteboardAdapter, @unchecked Sendable {
    /// concealed 标记类型（密码管理器不记录带此标记的条目）。
    public static let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    /// transient 标记类型（条目不进入历史/同步）。
    public static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")

    private let pasteboard: NSPasteboard

    /// 公开构造（默认系统总剪贴板；命名剪贴板仅供受控场景注入）。
    public init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    public func snapshot() -> ClipboardPasteboardSnapshot {
        onPasteboard {
            let types = pasteboard.types?.map(\.rawValue) ?? []
            return ClipboardPasteboardSnapshot(
                text: pasteboard.string(forType: .string),
                pngData: pasteboard.data(forType: .png),
                changeCount: Int64(pasteboard.changeCount),
                concealed: types.contains(Self.concealedType.rawValue)
                    || types.contains(Self.transientType.rawValue),
                declaredTypes: types.sorted()
            )
        }
    }

    public func write(text: String?, pngData: Data?, concealed: Bool) -> Int64 {
        onPasteboard {
            _ = pasteboard.clearContents()
            var declared: [NSPasteboard.PasteboardType] = []
            if text != nil { declared.append(.string) }
            if pngData != nil { declared.append(.png) }
            if concealed {
                declared.append(Self.concealedType)
                declared.append(Self.transientType)
            }
            pasteboard.declareTypes(declared, owner: nil)
            if let text { pasteboard.setString(text, forType: .string) }
            if let pngData { pasteboard.setData(pngData, forType: .png) }
            if concealed {
                pasteboard.setString("", forType: Self.concealedType)
                pasteboard.setString("", forType: Self.transientType)
            }
            return Int64(pasteboard.changeCount)
        }
    }

    @discardableResult
    public func clearIfUnchanged(since changeCount: Int64) -> Bool {
        onPasteboard {
            guard Int64(pasteboard.changeCount) == changeCount else { return false }
            _ = pasteboard.clearContents()
            return true
        }
    }

    /// NSPasteboard 只在主线程操作；非主线程调用方切到主队列同步执行。
    private func onPasteboard<T>(_ body: () -> T) -> T {
        if Thread.isMainThread { return body() }
        return DispatchQueue.main.sync(execute: body)
    }
}

// MARK: - 内存替身（测试）

/// 内存剪贴板适配器：供单元测试在无系统剪贴板污染下确定性验证读写、标记与 TTL。
public final class InMemoryClipboardPasteboard: ClipboardPasteboardAdapter, @unchecked Sendable {
    private let lock = NSLock()
    private var storedText: String?
    private var storedPNGData: Data?
    private var changeCount: Int64 = 0
    private var concealedFlag = false
    private var types: [String] = []
    private var clearInvocationCount = 0

    /// 公开构造（空剪贴板）。
    public init() {}

    /// 当前文本（测试断言用）。
    public var currentText: String? {
        lock.lock()
        defer { lock.unlock() }
        return storedText
    }

    /// 当前 PNG 数据（测试断言用）。
    public var currentPNGData: Data? {
        lock.lock()
        defer { lock.unlock() }
        return storedPNGData
    }

    /// 当前是否带 concealed 标记（测试断言用）。
    public var isConcealed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return concealedFlag
    }

    /// 当前声明类型列表（测试断言用）。
    public var declaredTypes: [String] {
        lock.lock()
        defer { lock.unlock() }
        return types
    }

    /// 当前变更计数（测试断言用）。
    public var currentChangeCount: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return changeCount
    }

    /// TTL 清理实际生效次数（变更计数仍匹配且完成清除的次数）。
    public var clearCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return clearInvocationCount
    }

    public func snapshot() -> ClipboardPasteboardSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return ClipboardPasteboardSnapshot(
            text: storedText, pngData: storedPNGData, changeCount: changeCount,
            concealed: concealedFlag, declaredTypes: types
        )
    }

    public func write(text: String?, pngData: Data?, concealed: Bool) -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        storedText = text
        storedPNGData = pngData
        concealedFlag = concealed
        var declared: [String] = []
        if text != nil { declared.append(NSPasteboard.PasteboardType.string.rawValue) }
        if pngData != nil { declared.append(NSPasteboard.PasteboardType.png.rawValue) }
        if concealed {
            declared.append(NSPasteboardClipboardAdapter.concealedType.rawValue)
            declared.append(NSPasteboardClipboardAdapter.transientType.rawValue)
        }
        types = declared.sorted()
        changeCount += 1
        return changeCount
    }

    @discardableResult
    public func clearIfUnchanged(since expectedChangeCount: Int64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard changeCount == expectedChangeCount else { return false }
        storedText = nil
        storedPNGData = nil
        concealedFlag = false
        types = []
        changeCount += 1
        clearInvocationCount += 1
        return true
    }
}

// MARK: - 能力处理器

/// clipboard.read / clipboard.write 后端。
public final class ClipboardCapabilityHandler: PlatformCapabilityHandling, @unchecked Sendable {
    /// concealed 标记类型标识（与真实适配器共用同一常量口径）。
    public static let concealedTypeIdentifier = "org.nspasteboard.ConcealedType"
    /// transient 标记类型标识。
    public static let transientTypeIdentifier = "org.nspasteboard.TransientType"
    /// TTL 上限（秒）：超出该上限的延时清理请求以 invalidState 拒绝。
    public static let maximumTTLSeconds: Double = 86_400

    private let pasteboard: any ClipboardPasteboardAdapter
    private let pasteToFrontmostHook: (@Sendable () async -> Void)?
    private let ttlScheduler: ClipboardTTLScheduler

    /// 公开构造：注入剪贴板适配、粘贴钩子（可选）与 TTL 调度器（可选）。
    public init(
        pasteboard: any ClipboardPasteboardAdapter,
        pasteToFrontmostHook: (@Sendable () async -> Void)? = nil,
        ttlScheduler: ClipboardTTLScheduler? = nil
    ) {
        self.pasteboard = pasteboard
        self.pasteToFrontmostHook = pasteToFrontmostHook
        self.ttlScheduler = ttlScheduler ?? Self.defaultTTLScheduler
    }

    /// 生产构造：真实 NSPasteboard.general 适配器。
    public convenience init(
        pasteToFrontmostHook: (@Sendable () async -> Void)? = nil,
        ttlScheduler: ClipboardTTLScheduler? = nil
    ) {
        self.init(
            pasteboard: NSPasteboardClipboardAdapter(),
            pasteToFrontmostHook: pasteToFrontmostHook,
            ttlScheduler: ttlScheduler
        )
    }

    /// 默认 TTL 调度：全局队列延时执行（真实时钟仅用于生产装配）。
    static let defaultTTLScheduler: ClipboardTTLScheduler = { interval, work in
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + interval, execute: work)
    }

    public func handle(
        capability: CapabilityID,
        input: JSONValue,
        context: PlatformCapabilityContext
    ) async throws -> JSONValue {
        try context.checkCancellation()
        let object = try CapabilityJSONSupport.object(input, capability: capability)
        switch capability {
        case StandardCapabilityID.clipboardRead:
            return Self.readOutput(from: pasteboard.snapshot())
        case StandardCapabilityID.clipboardWrite:
            return try await handleWrite(object: object, capability: capability, context: context)
        default:
            throw PluginError.permissionDenied(
                "能力 \(capability.rawValue) 不属于剪贴板处理范围",
                operationID: context.childOperationID
            )
        }
    }

    /// clipboard.write：整表替换 + concealed 标记 + TTL 清理调度 + 粘贴钩子。
    private func handleWrite(
        object: [String: JSONValue], capability: CapabilityID, context: PlatformCapabilityContext
    ) async throws -> JSONValue {
        let text = try CapabilityJSONSupport.optionalString("text", in: object)
        var pngData: Data?
        if let encoded = try CapabilityJSONSupport.optionalString("imageBase64", in: object) {
            guard let decoded = Data(base64Encoded: encoded) else {
                throw PluginError.invalidState("字段 imageBase64 不是合法 Base64")
            }
            pngData = decoded
        }
        guard text != nil || pngData != nil else {
            throw PluginError.invalidState(
                "能力 \(capability.rawValue) 至少需要 text 或 imageBase64 之一"
            )
        }
        let concealed = try CapabilityJSONSupport.optionalBool("concealed", in: object)
        let pasteToFrontmost = try CapabilityJSONSupport.optionalBool(
            "pasteToFrontmost", in: object
        )
        let ttlSeconds = try CapabilityJSONSupport.optionalDouble("ttlSeconds", in: object)
        if let ttlSeconds {
            guard ttlSeconds.isFinite, ttlSeconds >= 0,
                ttlSeconds <= Self.maximumTTLSeconds else {
                throw PluginError.invalidState("字段 ttlSeconds 超出允许范围")
            }
        }

        let changeCount = pasteboard.write(text: text, pngData: pngData, concealed: concealed)
        try context.checkCancellation()

        if let ttlSeconds {
            let adapter = pasteboard
            ttlScheduler(ttlSeconds) {
                _ = adapter.clearIfUnchanged(since: changeCount)
            }
        }
        if pasteToFrontmost, let pasteToFrontmostHook {
            await pasteToFrontmostHook()
        }
        return .object([
            "written": .bool(true),
            "changeCount": .number(.int(changeCount))
        ])
    }

    /// clipboard.read 输出：仅包含存在的文本/图像与变更计数。
    private static func readOutput(from snapshot: ClipboardPasteboardSnapshot) -> JSONValue {
        var object: [String: JSONValue] = [
            "changeCount": .number(.int(snapshot.changeCount))
        ]
        if let text = snapshot.text { object["text"] = .string(text) }
        if let pngData = snapshot.pngData {
            object["imageBase64"] = .string(pngData.base64EncodedString())
        }
        return .object(object)
    }
}
