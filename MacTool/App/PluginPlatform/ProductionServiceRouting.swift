import Foundation
import PluginKernel
import PluginSDK

/// A late-bound registry breaks the lifecycle/registry construction cycle.
@MainActor
final class ProductionServiceRegistryBox {
    var registry: ServiceRegistry?
    var makeExternalBridge: (@MainActor (PluginID) -> ExternalServiceBridge)?
    var activateProvider: (@Sendable (PluginID) async throws -> Void)?
    func clients(manifest: PluginManifest, scope: ManagedPluginScope) -> any ServiceClients {
        ProductionBoundServiceClients(box: self, manifest: manifest, scope: scope)
    }
}

private struct ProductionBoundServiceClients: ServiceClients {
    let box: ProductionServiceRegistryBox
    let manifest: PluginManifest
    let scope: ManagedPluginScope
    func client<I: Codable & Sendable, O: Codable & Sendable>(
        for selection: ServiceSelection, definition: ServiceDefinition<I, O>
    ) async throws -> any ServiceClient<I, O> {
        guard let registry = await box.registry else {
            throw PluginError.invalidState("服务注册表尚未完成组装")
        }
        let configuration = registry.configuration
        if let providing = configuration.catalog.serviceProviding(for: selection.providerID),
           let providerManifest = configuration.catalog.manifest(for: providing.pluginID),
           case .process = providerManifest.execution {
            guard manifest.requires.contains(where: {
                $0.contract == definition.contractID && $0.versionRange.contains(definition.contractVersion)
            }) || manifest.provides.contains(where: {
                $0.contract == definition.contractID && $0.contractVersion == definition.contractVersion
            }) else { throw PluginError.permissionDenied("调用方未声明服务依赖") }
            guard providing.contractID == definition.contractID,
                  providing.contribution.contractVersion == definition.contractVersion,
                  Set(selection.requiredCapabilities).isSubset(of: Set(providing.contribution.capabilities)) else {
                throw PluginError.permissionDenied("服务契约或能力不匹配")
            }
            guard await configuration.isProviderAvailable(selection.providerID) else {
                throw PluginError.dependencyUnavailable("选定服务已停用")
            }
            guard await configuration.accountPolicy.isCallerAuthorized(callerPluginID: manifest.id, providerID: selection.providerID),
                  await configuration.accountPolicy.isConfigurationAuthorized(providerID: selection.providerID, configurationID: selection.configurationID)
            else { throw PluginError.permissionDenied("账户未授权") }
            if let activate = await box.activateProvider { try await activate(providing.pluginID) }
            guard let bridge = await box.makeExternalBridge?(providing.pluginID) else {
                throw PluginError.invalidState("外部服务执行器尚未组装")
            }
            let lease = try await configuration.leases.acquire(consumerPluginID: manifest.id,
                contractID: definition.contractID, providerID: selection.providerID, providerPluginID: providing.pluginID,
                configurationID: selection.configurationID, contractVersion: definition.contractVersion, scope: scope)
            return ProductionExternalServiceClient(bridge: bridge, definition: definition, selection: selection,
                leases: configuration.leases, leaseID: lease.leaseID)
        }
        return try await registry.clients(for: ServiceCallerContext(
            pluginID: manifest.id, manifest: manifest, scope: scope
        )).client(for: selection, definition: definition)
    }
}

/// Account IDs are explicit metadata; no wildcard accounts or provider fallback.
struct ProductionServiceAccountPolicy: ServiceAccountPolicy {
    let catalog: PluginCatalog
    let store: PluginManagementStore
    func authorizedConfigurationIDs(for providerID: ProviderID) async -> Set<String> {
        guard let providing = catalog.serviceProviding(for: providerID),
              let record = try? store.record(for: providing.pluginID),
              case .object(let metadata) = record.configurationMetadata,
              case .object(let accounts)? = metadata["serviceAccounts"],
              case .array(let values)? = accounts[providerID.rawValue] else { return [] }
        return Set(values.compactMap { if case .string(let value) = $0 { return value }; return nil })
    }
}

struct ProductionServiceOperationContext: OperationContext {
    let base: StaticOperationContext
    let clock: any OperationClock
    let deadline: Int64
    var identity: OperationIdentity { base.identity }
    var runtime: RuntimeIdentity { base.runtime }
    var remainingBudgetMs: Int64 { max(0, deadline - clock.nowMilliseconds) }
    var settings: any SettingsAccess { base.settings }
    var events: any OperationEvents { base.events }
    var capabilities: any CapabilityClient { base.capabilities }
    var resources: any ResourceAccess { base.resources }
    func checkCancellation() throws {
        try Task.checkCancellation()
        if remainingBudgetMs == 0 { throw PluginError.deadlineExceeded("服务调用期限已到") }
    }
}

private struct ProductionExternalServiceClient<I: Codable & Sendable, O: Codable & Sendable>: ServiceClient {
    let bridge: ExternalServiceBridge
    let definition: ServiceDefinition<I, O>
    let selection: ServiceSelection
    let leases: ServiceLeaseRegistry
    let leaseID: LeaseID
    func start(_ input: I, options: CallOptions) async throws -> any OperationCall<O> {
        guard leases.isActive(leaseID) else { throw PluginError.resourceExpired("服务租约已释放") }
        return try await bridge.start(definition: definition, selection: selection, input: input,
            parentOperationID: nil, options: options)
    }
}
