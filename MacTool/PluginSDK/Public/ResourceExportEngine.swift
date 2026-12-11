import Foundation

public struct ResourceHandoffRequest: Sendable {
    /// 数据对象标识。
    public let resourceID: ResourceID
    /// 生产者当前有效租约（用于校验资源与读访问）。
    public let sourceLeaseID: LeaseID
    /// 接收者插件命名空间 ID（由宿主裁决，插件不能自行改写）。
    public let targetPluginID: PluginID
    /// 接收者操作标识。
    public let targetOperationID: OperationID
    /// 交接用途（非空，≤ 128 码点）。
    public let purpose: String
    /// 接收者租约时长毫秒（nil 表示不设期限）。
    public let requestedDurationMilliseconds: Int64?
    /// 接收者的结果作用域（租约令牌与释放器登记于此；可缺省）。
    public let targetScope: (any PluginScope)?

    /// 公开构造：purpose 非空且 ≤ 128 码点、时长（出现时）≥ 1 毫秒。
    public init(
        resourceID: ResourceID,
        sourceLeaseID: LeaseID,
        targetPluginID: PluginID,
        targetOperationID: OperationID,
        purpose: String,
        requestedDurationMilliseconds: Int64? = nil,
        targetScope: (any PluginScope)? = nil
    ) throws {
        guard !purpose.isEmpty else {
            throw PluginError.invalidState("交接用途不能为空")
        }
        guard purpose.unicodeScalars.count <= 128 else {
            throw PluginError.invalidState("交接用途超过 128 码点")
        }
        if let requestedDurationMilliseconds, requestedDurationMilliseconds < 1 {
            throw PluginError.invalidState("交接租约时长必须 ≥ 1 毫秒")
        }
        self.resourceID = resourceID
        self.sourceLeaseID = sourceLeaseID
        self.targetPluginID = targetPluginID
        self.targetOperationID = targetOperationID
        self.purpose = purpose
        self.requestedDurationMilliseconds = requestedDurationMilliseconds
        self.targetScope = targetScope
    }
}

public protocol ResourceExportEngine: Sendable {
    func create(_ request: ResourceCreateRequest, ownerPluginID: PluginID, operation: any OperationContext) async throws -> ResourceLease
    func write(_ request: ResourceWriteRequest, ownerPluginID: PluginID, operation: any OperationContext) async throws -> ResourceWriteConfirmation
    func seal(_ request: ResourceSealRequest, ownerPluginID: PluginID, operation: any OperationContext) async throws -> SealedResource
    func release(_ request: ResourceReleaseRequest, ownerPluginID: PluginID, operation: any OperationContext) async throws -> Bool
    func handoffToResultScope(_ request: ResourceHandoffRequest, ownerPluginID: PluginID, operation: any OperationContext) async throws -> ResourceLease
}
