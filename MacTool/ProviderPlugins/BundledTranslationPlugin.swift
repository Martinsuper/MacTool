import Foundation
import PluginSDK

/// Local provider registered through exactly the same service contract as installed providers.
@MainActor
public final class BundledTranslationPlugin: PluginModule, NativePlugin {
    public static var pluginID: PluginID { get throws { try PluginID("mactool.provider.translation") } }
    private let provider: AppleTranslationProvider
    public init() { provider = AppleTranslationProvider() }
    public func register(in registrar: any PluginRegistrar) throws {
        try registrar.service(AppleTranslationProvider.serviceDefinition, provider: provider)
    }

    public func activate(context: any PluginContext) async throws { try Task.checkCancellation() }
    public func deactivate(reason: DeactivationReason) async {}
    public static func manifest() throws -> PluginManifest {
        try PluginManifest(json: .object([
            "manifestVersion": .number(.int(1)), "id": .string(pluginID.rawValue),
            "name": .string("Apple 本地翻译"), "version": .string("1.1.1"),
            "hostAPI": .string(">=1.0.0 <2.0.0"),
            "execution": .object(["mode": .string("inProcess"), "module": .string("ProviderPlugins"),
                "entrySymbol": .string("BundledTranslationPlugin")]),
            "capabilities": .array([.object(["id": .string("translation.translate"),
                "purpose": .string("使用系统本地翻译服务")])]),
            "provides": .array([.object([
                "contract": .string(TranslationServiceContract.contractID.rawValue),
                "contractVersion": .string(TranslationServiceContract.contractVersion.description),
                "providerID": .string(AppleTranslationProvider.providerID.rawValue),
                "capabilities": .array([.string("translation.translate")])
            ])])
        ]))
    }
}
