import Foundation
import PluginSDK

/// MarkReview 插件实例：清单命令的宿主侧入口，窗口呈现经 `ReviewPresenting`
/// 契约落到 ReviewWindowManager（HTTP 桥与宿主命令共用同一管理器实例）。
@MainActor
final class MarkReviewInstance: PluginModule, NativePlugin {
    private let manifest: PluginManifest
    private let manager: ReviewWindowManager
    private var active = false

    init(manifest: PluginManifest, manager: ReviewWindowManager) {
        self.manifest = manifest
        self.manager = manager
    }

    func register(in registrar: any PluginRegistrar) throws {
        for command in manifest.contributions.commands {
            let definition = CommandDefinition<JSONValue, JSONValue>(
                id: command.id,
                inputSchema: command.inputSchema,
                outputSchema: command.outputSchema,
                effect: .localMutation
            )
            try registrar.command(definition, handler: MarkReviewCommand { [weak self] params in
                guard let self else { throw PluginError.invalidState("插件已停止") }
                return try await self.handle(commandID: command.id.rawValue, params: params)
            })
        }
    }

    func activate(context: any PluginContext) async throws {
        guard !active else { return }
        active = true
        manager.startBridgeIfNeeded()
    }

    func deactivate(reason: DeactivationReason) async {
        guard active else { return }
        active = false
        manager.teardown()
    }

    private func handle(commandID: String, params: JSONValue) async throws -> JSONValue {
        guard active else { throw PluginError.invalidState("插件未激活") }
        let suffix = String(commandID.dropFirst((MarkReviewCatalog.pluginID + ".").count))
        switch suffix {
        case "status":
            let snapshot = await manager.remoteStatus() ?? manager.statusSnapshot()
            return .object([
                "running": .bool(snapshot.running),
                "windows": .array(snapshot.windows.map { .string($0) }),
                "pending": .number(.int(Int64(snapshot.pending)))
            ])
        case "open":
            let document = try Self.resolveDocument(params: params)
            let outcome = try await manager.present(document: document, waitForReview: false)
            return .object([
                "label": .string(outcome.label),
                "opened": .bool(true)
            ])
        case "review":
            let document = try Self.resolveDocument(params: params)
            do {
                let outcome = try await manager.present(document: document, waitForReview: true)
                guard let result = outcome.result else {
                    throw PluginError.businessFailure("审阅通道已关闭")
                }
                return Self.resultObject(result)
            } catch ReviewBridgeError.channelClosed {
                throw PluginError.businessFailure("审阅通道已关闭")
            }
        case "inbox":
            manager.openInbox()
            return .object(["opened": .bool(true)])
        default:
            throw PluginError.invalidState("未声明的命令：\(commandID)")
        }
    }

    /// 由命令输入解析待审阅文档（与 HTTP 层同一口径）：
    /// content 优先，其次读 file_path 文件，两者皆无结构化报错。
    private static func resolveDocument(params: JSONValue) throws -> MarkReviewDocument {
        let content = stringField(params, "content")
        let filePath = stringField(params, "file_path")
        let title = stringField(params, "title")
        if let content {
            return MarkReviewDocument(content: content, filePath: filePath, title: title, requestId: nil)
        }
        if let filePath {
            do {
                let text = try String(contentsOfFile: filePath, encoding: .utf8)
                return MarkReviewDocument(content: text, filePath: filePath, title: title, requestId: nil)
            } catch {
                throw PluginError.businessFailure("无法读取文件 \(filePath)：\(error.localizedDescription)")
            }
        }
        throw PluginError.businessFailure("必须提供 content 或 file_path 之一")
    }

    private static func resultObject(_ result: MarkReviewResult) -> JSONValue {
        .object([
            "status": .string(result.status),
            "content": .string(result.content),
            "comment": result.comment.map { JSONValue.string($0) } ?? .null,
            "file_path": result.filePath.map { JSONValue.string($0) } ?? .null
        ])
    }

    private static func stringField(_ object: JSONValue, _ key: String) -> String? {
        guard case .object(let fields) = object, case .string(let value) = fields[key] else { return nil }
        return value
    }
}

/// 类型擦除命令处理器（与 PassVaultCommand 同构）：执行前先查取消。
private struct MarkReviewCommand: CommandHandler {
    let action: @MainActor @Sendable (JSONValue) async throws -> JSONValue

    init(_ action: @escaping @MainActor @Sendable (JSONValue) async throws -> JSONValue) {
        self.action = action
    }

    func execute(_ input: JSONValue, context: any OperationContext) async throws -> JSONValue {
        try context.checkCancellation()
        return try await action(input)
    }
}
