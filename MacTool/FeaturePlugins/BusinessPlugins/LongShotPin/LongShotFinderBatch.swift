//
// LongShotFinderBatch.swift
// MacTool 插件平台 · FeaturePlugins 模块 · BusinessPlugins/LongShotPin
//
// Finder 批量工具（T50）：
// - 文件引用只接受相对路径（拒绝绝对路径、`..` 段、空段、scheme
//   与控制字符），真实文件副作用经注入缝隙冻结三动作：定位显示、
//   移入废纸篓、复制到目录；真实 Finder 落地归 App 接线层；
// - 批量执行逐项独立汇总：部分失败不回滚已成功项，失败只记录
//   `PluginError` 类别（不回显缝隙错误消息，避免绝对路径与凭据
//   面泄漏）；项间在每项开始前协作检查取消，已取消则剩余项记
//   cancelled 且不再触达缝隙；
// - 去重口径冻结：按（相对路径，动作）去重，首次出现优先，
//   重复项不进入结果、每唯一项至多触达缝隙一次；
// - 空批次直接成功。批量结果只含相对路径级标识；
// - 本文件仅导入 Foundation 与 PluginSDK。
//

import Foundation
import PluginSDK

// MARK: - 相对路径引用

/// 相对路径校验：拒绝空值、绝对路径、scheme、空段、`.`/`..` 段、
/// 反斜杠与控制字符（上限 512 字节）。供文件引用与复制目标共用。
enum LongShotFinderRelativePath {
    static let maximumBytes = 512

    static func isValid(_ path: String) -> Bool {
        guard !path.isEmpty, path.utf8.count <= maximumBytes else { return false }
        guard !path.hasPrefix("/"), !path.hasPrefix("\\") else { return false }
        guard !path.contains("://") else { return false }
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !segments.isEmpty else { return false }
        for segment in segments {
            let piece = String(segment)
            guard !piece.isEmpty, piece != ".", piece != ".." else { return false }
            guard !piece.contains("\\") else { return false }
            for scalar in piece.unicodeScalars {
                let value = scalar.value
                if value < 0x20 || value == 0x7F { return false }
            }
        }
        return true
    }

    static func validated(_ path: String, role: String) throws -> String {
        guard isValid(path) else {
            throw PluginError.invalidState("\(role)必须是合法相对路径（拒绝绝对路径与越界段）")
        }
        return path
    }
}

/// Finder 文件引用：相对路径级标识（不接受绝对路径原文）。
public struct LongShotFinderFileReference: Sendable, Hashable {
    /// 相对路径（如 `shots/a.png` 或 `a.png`）。
    public let relativePath: String

    /// 文件名级标识（相对路径末段；结果回显口径）。
    public var fileName: String {
        String(relativePath.split(separator: "/", omittingEmptySubsequences: false).last ?? "")
    }

    /// 批量结果标识：相对路径（绝不为绝对路径）。
    public var resultIdentifier: String { relativePath }

    /// 公开构造：须为合法相对路径，否则抛 `PluginError`（invalidState）。
    public init(_ relativePath: String) throws {
        self.relativePath = try LongShotFinderRelativePath.validated(
            relativePath, role: "Finder 文件引用")
    }
}

extension LongShotFinderFileReference: Codable {
    /// 解码路径同样执行相对路径校验。
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let rawValue = try container.decode(String.self)
        guard LongShotFinderRelativePath.isValid(rawValue) else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath,
                      debugDescription: "Finder 文件引用非法（非合法相对路径）"))
        }
        self.relativePath = rawValue
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(relativePath)
    }
}

/// 复制目标目录：相对目录路径（校验口径与文件引用相同）。
public struct LongShotFinderCopyDestination: Sendable, Hashable {
    /// 相对目录路径。
    public let relativeDirectory: String

    /// 公开构造：须为合法相对路径，否则抛 `PluginError`（invalidState）。
    public init(_ relativeDirectory: String) throws {
        self.relativeDirectory = try LongShotFinderRelativePath.validated(
            relativeDirectory, role: "复制目标目录")
    }
}

extension LongShotFinderCopyDestination: Codable {
    /// 解码路径同样执行相对路径校验。
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let rawValue = try container.decode(String.self)
        guard LongShotFinderRelativePath.isValid(rawValue) else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath,
                      debugDescription: "复制目标目录非法（非合法相对路径）"))
        }
        self.relativeDirectory = rawValue
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(relativeDirectory)
    }
}

// MARK: - 动作与批量项

/// Finder 动作类别（结果回显口径）。
public enum LongShotFinderActionKind: String, CaseIterable, Sendable, Hashable, Codable {
    /// 在 Finder 中定位显示。
    case revealInFinder
    /// 移入废纸篓。
    case moveToTrash
    /// 复制到指定目录。
    case copyToDirectory
}

/// Finder 单项动作：三动作冻结（定位显示 / 移入废纸篓 / 复制到目录）。
public enum LongShotFinderAction: Sendable, Hashable, Codable {
    /// 在 Finder 中定位显示文件。
    case revealInFinder
    /// 将文件移入废纸篓。
    case moveToTrash
    /// 将文件复制到目标目录。
    case copyToDirectory(destination: LongShotFinderCopyDestination)

    /// 动作类别（结果回显口径）。
    public var kind: LongShotFinderActionKind {
        switch self {
        case .revealInFinder: return .revealInFinder
        case .moveToTrash: return .moveToTrash
        case .copyToDirectory: return .copyToDirectory
        }
    }
}

/// Finder 批量项：文件引用 + 动作。
public struct LongShotFinderBatchItem: Sendable, Hashable {
    /// 目标文件（相对路径引用）。
    public let file: LongShotFinderFileReference
    /// 对该文件的动作。
    public let action: LongShotFinderAction

    /// 公开构造。
    public init(file: LongShotFinderFileReference, action: LongShotFinderAction) {
        self.file = file
        self.action = action
    }
}

// MARK: - 文件动作缝隙

/// Finder 文件动作缝隙：真实 Finder 副作用由 App 接线层实现
/// （本层不触碰文件系统）。实现须协作响应任务取消：已取消时
/// 确定性抛错且不产生迟到副作用；失败以 `PluginError` 回传
/// 类别（错误消息不得回显绝对路径或凭据，执行器只记录类别）。
public protocol LongShotFinderFileActions: Sendable {
    /// 在 Finder 中定位显示文件。
    func revealInFinder(file: LongShotFinderFileReference) async throws
    /// 将文件移入废纸篓。
    func moveToTrash(file: LongShotFinderFileReference) async throws
    /// 将文件复制到目标目录。
    func copyToDirectory(
        file: LongShotFinderFileReference,
        destination: LongShotFinderCopyDestination
    ) async throws
}

// MARK: - 逐项结果与批量汇总

/// Finder 单项执行结局：成功 / 失败（只记错误类别）/ 已取消。
/// 失败类别来自 `PluginError.kind`；非 PluginError 失败记 nil
/// （未知类别），绝不携带缝隙原始错误消息。
public enum LongShotFinderItemOutcome: Sendable, Hashable, Codable {
    /// 已成功（缝隙已确认完成）。
    case succeeded
    /// 已失败：`failureKind` 为 PluginError 类别；nil 表示非
    /// PluginError 的未知类别失败。
    case failed(failureKind: PlatformErrorKind?)
    /// 已取消：执行前或执行中任务被取消，该项未确认成功。
    case cancelled
}

/// Finder 单项结果：只含相对路径级标识、动作类别与结局，
/// 不回显绝对路径、凭据或缝隙错误原文。
public struct LongShotFinderItemResult: Sendable, Hashable, Codable {
    /// 文件标识（相对路径级）。
    public let fileIdentifier: String
    /// 动作类别。
    public let actionKind: LongShotFinderActionKind
    /// 执行结局。
    public let outcome: LongShotFinderItemOutcome

    /// 公开构造（通常由批量执行器签发）。
    public init(
        fileIdentifier: String,
        actionKind: LongShotFinderActionKind,
        outcome: LongShotFinderItemOutcome
    ) {
        self.fileIdentifier = fileIdentifier
        self.actionKind = actionKind
        self.outcome = outcome
    }
}

/// Finder 批量结果：去重后的逐项结果（首次出现序）与可观测计数。
/// 计数由逐项结局派生（不单独存储，避免口径漂移）。
public struct LongShotFinderBatchResult: Sendable, Hashable, Codable {
    /// 逐项结果（已按冻结口径去重）。
    public let items: [LongShotFinderItemResult]

    /// 成功数。
    public var succeededCount: Int {
        items.reduce(0) { $0 + ($1.outcome == .succeeded ? 1 : 0) }
    }

    /// 失败数。
    public var failedCount: Int {
        items.reduce(0) { sum, item in
            if case .failed = item.outcome { return sum + 1 }
            return sum
        }
    }

    /// 已取消数。
    public var cancelledCount: Int {
        items.reduce(0) { $0 + ($1.outcome == .cancelled ? 1 : 0) }
    }

    /// 是否全部成功（空批次为 true）。
    public var isCompleteSuccess: Bool {
        failedCount == 0 && cancelledCount == 0
    }

    /// 公开构造。
    public init(items: [LongShotFinderItemResult]) {
        self.items = items
    }
}

// MARK: - 批量执行器

/// Finder 批量执行器：经注入缝隙逐项执行，逐项独立汇总。
/// 语义冻结：部分失败不回滚已成功项；每项开始前协作检查
/// `Task.isCancelled`，已取消的剩余项记 cancelled 且不再
/// 触达缝隙；缝隙抛 CancellationError / cancelled 类别按
/// cancelled 归因。执行器本身不抛错——失败全部进入结果。
public struct LongShotFinderBatchExecutor: Sendable {
    private let actions: any LongShotFinderFileActions

    /// 公开构造：注入文件动作缝隙（真实 Finder 副作用归接线层）。
    public init(actions: any LongShotFinderFileActions) {
        self.actions = actions
    }

    /// 执行批量操作并返回汇总（不抛错）。
    /// 去重：按（相对路径，动作）首次优先；空批次直接成功。
    public func execute(
        items: [LongShotFinderBatchItem]
    ) async -> LongShotFinderBatchResult {
        let uniqueItems = Self.deduplicated(items)
        var results: [LongShotFinderItemResult] = []
        results.reserveCapacity(uniqueItems.count)

        for item in uniqueItems {
            if Task.isCancelled {
                results.append(Self.cancelledResult(for: item))
                continue
            }
            do {
                switch item.action {
                case .revealInFinder:
                    try await actions.revealInFinder(file: item.file)
                case .moveToTrash:
                    try await actions.moveToTrash(file: item.file)
                case .copyToDirectory(let destination):
                    try await actions.copyToDirectory(
                        file: item.file, destination: destination)
                }
                results.append(LongShotFinderItemResult(
                    fileIdentifier: item.file.resultIdentifier,
                    actionKind: item.action.kind,
                    outcome: .succeeded))
            } catch is CancellationError {
                results.append(Self.cancelledResult(for: item))
            } catch let error as PluginError {
                if error.kind == .cancelled {
                    results.append(Self.cancelledResult(for: item))
                } else {
                    results.append(LongShotFinderItemResult(
                        fileIdentifier: item.file.resultIdentifier,
                        actionKind: item.action.kind,
                        outcome: .failed(failureKind: error.kind)))
                }
            } catch {
                results.append(LongShotFinderItemResult(
                    fileIdentifier: item.file.resultIdentifier,
                    actionKind: item.action.kind,
                    outcome: .failed(failureKind: nil)))
            }
        }
        return LongShotFinderBatchResult(items: results)
    }

    /// 取消结果构造（相对路径级标识，与成功/失败口径一致）。
    private static func cancelledResult(
        for item: LongShotFinderBatchItem
    ) -> LongShotFinderItemResult {
        LongShotFinderItemResult(
            fileIdentifier: item.file.resultIdentifier,
            actionKind: item.action.kind,
            outcome: .cancelled)
    }

    /// 去重：按（文件，动作）首次优先，保首次出现序。
    private static func deduplicated(
        _ items: [LongShotFinderBatchItem]
    ) -> [LongShotFinderBatchItem] {
        var seen = Set<LongShotFinderBatchItem>()
        var unique: [LongShotFinderBatchItem] = []
        unique.reserveCapacity(items.count)
        for item in items where seen.insert(item).inserted {
            unique.append(item)
        }
        return unique
    }
}
