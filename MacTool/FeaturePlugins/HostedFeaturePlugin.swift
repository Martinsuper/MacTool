import Foundation
import PluginSDK

/// Native feature adapter. The composition root supplies UI/system adapters;
/// the kernel owns when they start and stop, including partial activation cleanup.
@MainActor
public final class HostedFeaturePlugin: PluginModule, NativePlugin {
    private let definition: CommandDefinition<JSONValue, JSONValue>
    private let prepare: @MainActor () -> Void
    private let start: @MainActor () -> Void
    private let stop: @MainActor () -> Void
    private let invoke: @MainActor () -> Void

    public init(manifest: PluginManifest, prepare: @escaping @MainActor () -> Void,
                start: @escaping @MainActor () -> Void, stop: @escaping @MainActor () -> Void,
                invoke: @escaping @MainActor () -> Void) throws {
        guard let command = manifest.contributions.commands.first else {
            throw PluginError.invalidState("原生功能缺少命令声明")
        }
        definition = CommandDefinition(id: command.id, inputSchema: command.inputSchema,
            outputSchema: command.outputSchema, effect: command.effect ?? .localMutation)
        self.prepare = prepare; self.start = start; self.stop = stop; self.invoke = invoke
    }

    public func register(in registrar: any PluginRegistrar) throws {
        try registrar.command(definition, handler: FeatureCommand(invoke: invoke))
    }

    public func activate(context: any PluginContext) async throws {
        try Task.checkCancellation()
        prepare()
        start()
    }

    public func deactivate(reason: DeactivationReason) async { stop() }
}

private struct FeatureCommand: CommandHandler {
    let invoke: @MainActor @Sendable () -> Void
    func execute(_ input: JSONValue, context: any OperationContext) async throws -> JSONValue {
        try context.checkCancellation()
        await invoke()
        return .object([:])
    }
}
