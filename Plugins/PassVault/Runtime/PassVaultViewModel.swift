// swiftlint:disable file_length
// 本文件集中 ViewModel 全部状态与命令，拆分专项前显式豁免行数门槛（类体量门槛为存量超限，见 README lint 基线）。
import Foundation
import PluginSDK

/// 窗口顶部标签；待确认不再是页签，改横幅就地批准。selectedTab 公开供窗口控制器选中“设置”。
enum PassVaultTab: String, CaseIterable, Identifiable {
    case vault
    case audit
    case sync
    case settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .vault: return "保险库"
        case .audit: return "审计"
        case .sync: return "同步"
        case .settings: return "设置"
        }
    }

    var systemImage: String {
        switch self {
        case .vault: return "lock.fill"
        case .audit: return "list.bullet.clipboard"
        case .sync: return "cloud"
        case .settings: return "gearshape"
        }
    }
}

// MARK: - DTO（字段对齐 pv-ipc protocol.rs、pv-core models.rs 与 pv-service 实际载荷）

/// item_list 元数据行（ItemMeta：id/title/url/username/tags，其余字段忽略）。
struct ItemMetaDTO: Decodable, Identifiable, Hashable {
    let id: Int64
    let title: String
    let username: String?
    let url: String?
    let tags: [String]

    private enum CodingKeys: String, CodingKey { case id, title, username, url, tags }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(Int64.self, forKey: .id)
        title = try container.decode(String.self, forKey: .title)
        username = try container.decodeIfPresent(String.self, forKey: .username)
        url = try container.decodeIfPresent(String.self, forKey: .url)
        tags = try container.decodeIfPresent([String].self, forKey: .tags) ?? []
    }
}

/// item_get 详情（VaultItem：id/title/url/username/notes/tags/fields，字段仅名与敏感标记）。
struct ItemDetailDTO: Decodable, Hashable {
    let id: Int64
    let title: String
    let url: String?
    let username: String?
    let notes: String?
    let tags: [String]
    let fields: [FieldDTO]

    private enum CodingKeys: String, CodingKey { case id, title, url, username, notes, tags, fields }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(Int64.self, forKey: .id)
        title = try container.decode(String.self, forKey: .title)
        url = try container.decodeIfPresent(String.self, forKey: .url)
        username = try container.decodeIfPresent(String.self, forKey: .username)
        notes = try container.decodeIfPresent(String.self, forKey: .notes)
        tags = try container.decodeIfPresent([String].self, forKey: .tags) ?? []
        fields = try container.decodeIfPresent([FieldDTO].self, forKey: .fields) ?? []
    }
}

/// 条目字段元数据（VaultField：id/name/sensitive）。
struct FieldDTO: Decodable, Hashable, Identifiable {
    let id: Int64
    let name: String
    let sensitive: Bool
}

/// 审计行（pv-service audit_tail 载荷：ts/actor/action/subject/detail）。
struct AuditRowDTO: Decodable, Hashable {
    let ts: Int64
    let actor: String
    let action: String
    let subject: String
    let detail: String
}

/// 待确认请求（PendingRequestInfo：id/caller/reason/age_secs/expires_secs/attempts）。
struct PendingDTO: Decodable, Identifiable, Hashable {
    let id: String
    let caller: String
    let reason: String
    let ageSecs: Int64
    let expiresSecs: Int64
    let attempts: Int64

    private enum CodingKeys: String, CodingKey {
        case id, caller, reason, attempts
        case ageSecs = "age_secs"
        case expiresSecs = "expires_secs"
    }
}

/// pending_list 载荷（{requests:[…]}）。
struct PendingListDTO: Decodable {
    let requests: [PendingDTO]
}

/// 同步设备（PeerInfo：device_id/name/fingerprint/is_self）。
struct PeerDTO: Decodable, Identifiable, Hashable {
    let deviceID: String
    let name: String
    let fingerprint: String
    let isSelf: Bool

    var id: String { deviceID }

    private enum CodingKeys: String, CodingKey {
        case name, fingerprint
        case deviceID = "device_id"
        case isSelf = "is_self"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        deviceID = try container.decode(String.self, forKey: .deviceID)
        name = try container.decode(String.self, forKey: .name)
        fingerprint = try container.decodeIfPresent(String.self, forKey: .fingerprint) ?? ""
        isSelf = try container.decodeIfPresent(Bool.self, forKey: .isSelf) ?? false
    }
}

// PendingJoinDTO 与 sync_authorize 已随旧式授权加入流程一并删除：
// 配对码直连是唯一的入网方式（守护进程不再下发 pending_joins）。

/// sync_devices 载荷（{peers:[…]}）。
struct SyncDevicesDTO: Decodable {
    let peers: [PeerDTO]

    private enum CodingKeys: String, CodingKey {
        case peers
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        peers = try container.decodeIfPresent([PeerDTO].self, forKey: .peers) ?? []
    }
}

/// sync_status 的单个中继条目（{index, kind, 非秘密定位字段}，双写时 ≥2 项）。
struct RelayInfoDTO: Decodable, Identifiable {
    let index: Int
    let kind: String
    let endpoint: String?
    let region: String?
    let bucket: String?
    let prefix: String?
    let virtualHostStyle: Bool?
    let path: String?
    var id: Int { index }

    private enum CodingKeys: String, CodingKey {
        case index, kind, endpoint, region, bucket, prefix, path
        case virtualHostStyle = "virtual_host_style"
    }

    /// 列表副标题：S3 显示「bucket@region」，fs 显示路径。
    var subtitle: String {
        if kind == "fs" {
            return path ?? ""
        }
        let b = bucket ?? ""
        let r = region ?? ""
        return r.isEmpty ? b : "\(b)@\(r)"
    }
}

extension JSONValue {
    /// 同步状态等口袋字段的展示文本（字符串原样，数字/布尔转文本，对象紧凑编码）。
    var pvDisplayString: String {
        switch self {
        case .null:
            return "—"
        case .bool(let value):
            return value ? "true" : "false"
        case .string(let value):
            return value
        case .number(let number):
            switch number {
            case .int(let value): return String(value)
            case .double(let value): return String(value)
            }
        case .array, .object:
            return StrictJSON.encodeString(self)
        }
    }
}

/// 主窗口状态与命令：全部经 PassVaultInstance.performForUI 调守护进程，
/// 建库/入网格为静态桥接调用（于后台任务执行后经 openBridgeAfterSetup 开桥）。
@MainActor
// swiftlint:disable:next type_body_length
final class PassVaultViewModel: ObservableObject {
    private weak var instance: PassVaultInstance?

    /// 当前分段；可被窗口控制器设置为 settings。
    @Published var selectedTab: PassVaultTab = .vault
    /// 保险库搜索词（回车时触发 search）。
    @Published var query: String = ""

    @Published private(set) var needsSetup: Bool
    @Published private(set) var locked = false
    @Published private(set) var items: [ItemMetaDTO] = []
    @Published var selectedID: Int64?
    @Published private(set) var detail: ItemDetailDTO?
    @Published private(set) var auditRows: [AuditRowDTO] = []
    @Published private(set) var pendingList: [PendingDTO] = []
    /// 应用内弹窗审批（agent `resolve` 披露时登记，点横幅按钮应答）。
    @Published private(set) var popupApprovals: [PopupApprovalInfo] = []
    /// sync_status 整包口袋字典（enabled/vault_id/… 按 key 取值）。
    @Published private(set) var syncStatus: [String: JSONValue] = [:]
    @Published private(set) var syncPeers: [PeerDTO] = []
    /// sync_status 的中继列表（双写时 ≥2 项，index 0 为主中继）。
    @Published private(set) var syncRelays: [RelayInfoDTO] = []
    /// 最近一次 sync_now 报告的逐中继滞后对象数（index 对齐 relays）。
    @Published private(set) var relayLagObjects: [Int] = []
    /// 同步页专属提示（网络/鉴权等同步错误只在这里呈现，不走全局消息条，
    /// 避免打断保险库的正常使用）；友好文案 + 原始详情分开存。
    @Published private(set) var syncNotice: String?
    @Published private(set) var syncNoticeDetail: String?
    /// 最近一次生成的配对码（内存态，含保险库密钥；页面隐藏后应清除，不落盘）。
    @Published private(set) var generatedPairingCode: String?
    @Published var message: String?
    @Published private(set) var messageIsError = false
    @Published private(set) var busy = false
    @Published private(set) var joinProgress: [String] = []

    init(instance: PassVaultInstance) {
        self.instance = instance
        needsSetup = instance.uiNeedsSetup
    }

    var syncEnabled: Bool { syncStatus["enabled"] == .bool(true) }
    /// 同步已配置（sync.json 存在）但运行时没起来时为 true（与 enabled 区分）。
    var syncConfigured: Bool { syncStatus["configured"] == .bool(true) }
    /// 同步页要展示的友好提示：优先守护进程下发的 error_friendly，
    /// 其次本地 RPC 失败时设置的 syncNotice。
    var syncFriendlyNotice: String? {
        if case .string(let text) = syncStatus["error_friendly"] ?? .null, !text.isEmpty {
            return text
        }
        return syncNotice
    }

    /// 守护进程分类的同步错误类型（network/auth/protocol/other），无则 nil。
    var syncErrorKind: String? {
        if case .string(let kind) = syncStatus["error_kind"] ?? .null, !kind.isEmpty {
            return kind
        }
        return nil
    }

    /// 原始错误详情（展开「详情」时显示；优先守护进程 error，其次本地原始错误）。
    var syncErrorDetail: String? {
        if case .string(let text) = syncStatus["error"] ?? .null, !text.isEmpty {
            return text
        }
        return syncNoticeDetail
    }

    /// 把同步相关的原始错误映射为友好文案并存入同步页提示（不动全局消息条）。
    /// 与守护进程 classify_sync_error 同一套关键词口径。
    private func setSyncNotice(_ raw: String) {
        syncNotice = Self.friendlySyncError(raw)
        syncNoticeDetail = raw
    }

    static func friendlySyncError(_ raw: String) -> String {
        let t = raw.lowercased()
        let networkMarkers = [
            "temporary", "error sending request", "send http request",
            "timed out", "timeout", "dns", "failed to lookup",
            "name or service not known", "connection refused",
            "connection reset", "network is unreachable"
        ]
        if networkMarkers.contains(where: { t.contains($0) }) {
            return "中继网络暂时不可达，本地数据不受影响，将自动重试；恢复后自动同步。"
        }
        if t.contains("accessdenied") || t.contains("access denied")
            || t.contains("signaturedoesnotmatch") || t.contains("invalidaccesskeyid")
            || t.contains("invalid access key") || t.contains("forbidden") {
            return "中继凭据或权限被拒绝，请检查中继配置（Access Key/Secret 与桶权限）。"
        }
        if t.contains("meta.json missing") || t.contains("belongs to another vault")
            || t.contains("revoked") || t.contains("sync protocol") {
            return "同步数据异常（注册表缺失/版本回退/设备被撤销），请展开详情查看。"
        }
        return "同步出现错误，详情如下；本地数据不受影响。"
    }

    var vaultPathText: String { instance?.uiVaultPath ?? "" }
    var windowHotkeyLabelText: String { instance?.uiWindowHotkeyLabel ?? "" }
    var socketPathText: String { instance?.uiSocketPath ?? "" }

    // MARK: - 内部工具

    private func setError(_ text: String) {
        message = text
        messageIsError = true
    }

    private func setSuccess(_ text: String) {
        message = text
        messageIsError = false
    }

    /// 失败文本含 locked 时置锁定态并收起详情；返回是否识别为锁定。
    @discardableResult
    private func noteLocked(_ text: String) -> Bool {
        guard text.lowercased().contains("locked") else { return false }
        locked = true
        detail = nil
        return true
    }

    /// call 的结果：失败为描述字符串（类内部形态，不对外暴露 Result）。
    private enum CallOutcome {
        case success(JSONValue)
        case failure(String)
    }

    private func call(_ method: String, params: JSONValue) async -> CallOutcome {
        guard let instance else { return .failure("插件实例已释放") }
        switch await instance.performForUI(method: method, params: params) {
        case .success(let value):
            return .success(value)
        case .failure(let error):
            noteLocked(error.message)
            return .failure(error.message)
        }
    }

    /// JSONValue 已解析为结构值，往返一次 JSON 编解码后用 Codable DTO 解码。
    private func decode<T: Decodable>(_ type: T.Type, from value: JSONValue) -> T? {
        try? JSONDecoder().decode(type, from: Data(StrictJSON.encode(value)))
    }

    /// 可空文本：空/纯空白转 JSON null（item_update 的 None 语义），其余去首尾空白。
    private func optionalText(_ text: String?) -> JSONValue {
        guard let text else { return .null }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? .null : .string(trimmed)
    }

    /// 标签文本：逗号拆分、逐项 trim、去空项。
    static func parseTags(_ text: String) -> [String] {
        text.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private func intField(_ key: String, in value: JSONValue) -> Int64 {
        if case .number(.int(let number)) = value[key] ?? .null {
            return number
        }
        return 0
    }

    // MARK: - 列表/详情拉取（内部，不单独开关 busy）

    private func fetchListLocked() async {
        let params: JSONValue = .object(["query": .string(query)])
        switch await call("item_list", params: params) {
        case .success(let result):
            if let decoded = decode([ItemMetaDTO].self, from: result) {
                items = decoded
            } else if case .array = result {
                items = []
            } else {
                setError("解析条目列表失败")
            }
        case .failure(let text):
            if !locked { setError(text) }
        }
    }

    private func fetchDetailLocked(id: Int64) async {
        let params: JSONValue = .object(["id_or_title": .string(String(id))])
        switch await call("item_get", params: params) {
        case .success(let result):
            if let decoded = decode(ItemDetailDTO.self, from: result) {
                detail = decoded
            } else {
                setError("解析条目详情失败")
            }
        case .failure(let text):
            if !locked { setError(text) }
        }
    }

    /// 状态→（未锁时按当前 query 拉列表→选中拉详情）；selectID 非空时优先选中该项。
    private func refreshLocked(selectID preferredID: Int64? = nil) async {
        guard !needsSetup else { return }
        switch await call("status", params: .object([:])) {
        case .success(let result):
            if result["locked"] == .bool(true) {
                locked = true
                items = []
                detail = nil
                selectedID = nil
                return
            }
            locked = false
        case .failure(let text):
            if !locked { setError(text) }
            return
        }
        await fetchListLocked()
        guard !locked else { return }
        let target = preferredID.flatMap { id in items.first { $0.id == id } } ?? items.first
        if let target {
            selectedID = target.id
            await fetchDetailLocked(id: target.id)
        } else {
            selectedID = nil
            detail = nil
        }
    }

    // MARK: - 公开命令

    /// 刷新：同步锁定态、列表与选中详情；解锁时顺带刷新待确认（横幅）与同步状态（顶部徽标）。
    func refresh() async {
        guard !needsSetup else { return }
        busy = true
        defer { busy = false }
        await refreshLocked()
        guard !needsSetup, !locked else { return }
        await loadPendingLocked()
        await loadSyncLocked()
    }

    /// 窗口唤出刷新：未加载过走全量 refresh（busy）；已有数据时静默保选中刷新，避免开窗整窗变灰。
    func refreshForShow() async {
        guard !needsSetup else { return }
        if items.isEmpty && detail == nil && syncStatus.isEmpty { await refresh(); return }
        await refreshLockedPreservingSelection()
        guard !needsSetup, !locked else { return }
        await loadPendingLocked()
        await loadSyncLocked()
    }

    /// 横幅轮询专用：不 toggle busy，未建库/已锁定时跳过，避免错误消息条打扰。
    func refreshPendingSilent() async {
        refreshPopupApprovals()
        guard !needsSetup, !locked else { return }
        await loadPendingLocked()
    }

    /// 静默刷新条目列表（远端同步应用后界面跟随）：保留当前选中，不 toggle busy。
    func refreshItemsSilent() async {
        guard !needsSetup else { return }
        await refreshLockedPreservingSelection()
    }

    private func refreshLockedPreservingSelection() async {
        switch await call("status", params: .object([:])) {
        case .success(let result):
            if result["locked"] == .bool(true) {
                locked = true
                items = []
                detail = nil
                selectedID = nil
                return
            }
            locked = false
        case .failure(let text):
            if !locked { setError(text) }
            return
        }
        await fetchListLocked()
        guard !locked else { return }
        if let selectedID, items.contains(where: { $0.id == selectedID }) {
            await fetchDetailLocked(id: selectedID)
        } else {
            selectedID = nil
            detail = nil
        }
    }

    /// 拉取应用内弹窗审批列表（静态 C API，便宜的本地锁查询）。
    func refreshPopupApprovals() {
        popupApprovals = PassVaultBridge.listApprovals()
    }

    /// 应答一条弹窗审批（批准后守护进程继续投放对应口令）。
    func completePopupApproval(_ approval: PopupApprovalInfo, approved: Bool) {
        let handled = PassVaultBridge.completeApproval(id: approval.id, approved: approved)
        popupApprovals.removeAll { $0.id == approval.id }
        if !handled {
            setError("该批准请求已过期")
        } else if !approved {
            setSuccess("已拒绝本次披露")
        }
    }

    func search(query: String) async {
        self.query = query
        guard !needsSetup else { return }
        busy = true
        defer { busy = false }
        await refreshLocked()
    }

    func select(id: Int64?) async {
        selectedID = id
        guard let id else {
            detail = nil
            return
        }
        busy = true
        defer { busy = false }
        await fetchDetailLocked(id: id)
    }

    /// 复制字段口令到剪贴板（resolve 的唯一披露路径，15 秒后自动清除）。
    func copyField(name: String) async {
        guard let id = detail?.id ?? selectedID else {
            setError("尚未选中条目")
            return
        }
        busy = true
        defer { busy = false }
        let params: JSONValue = .object([
            "ref": .string("pv://\(id)#\(name)"),
            "destination": .string("clipboard"),
            "ttl": .number(.int(15)),
            "caller": .string("mactool-plugin/ui")
        ])
        switch await call("resolve", params: params) {
        case .success:
            setSuccess("已复制，15 秒后自动清除")
        case .failure(let text):
            setError(text)
        }
    }

    func lock() async {
        busy = true
        defer { busy = false }
        let params: JSONValue = .object(["caller": .string("mactool-plugin/ui")])
        switch await call("lock", params: params) {
        case .success:
            setSuccess("已锁定")
            await refreshLocked()
        case .failure(let text):
            setError(text)
        }
    }

    /// 解锁（守护进程侧弹 Touch ID）。
    func unlock() async {
        busy = true
        defer { busy = false }
        let params: JSONValue = .object(["caller": .string("mactool-plugin/ui")])
        switch await call("unlock", params: params) {
        case .success:
            setSuccess("已解锁")
            locked = false
            await refreshLocked()
        case .failure(let text):
            setError(text)
        }
    }

    /// 新增条目；tags 由逗号文本拆分，fields 由 (名, 值) 构造（空名或空值行丢弃，
    /// 因此密码留空即建无字段条目，不落空密码行）。
    func addItem(title: String, username: String?, url: String?, notes: String?,
                 tagsText: String, fields: [(name: String, value: String)]) async {
        busy = true
        defer { busy = false }
        let fieldValues: [JSONValue] = fields.compactMap { field in
            let name = field.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !field.value.isEmpty else { return nil }
            return JSONValue.object(["name": .string(name), "value": .string(field.value)])
        }
        let params: JSONValue = .object([
            "title": .string(title.trimmingCharacters(in: .whitespacesAndNewlines)),
            "url": optionalText(url),
            "username": optionalText(username),
            "notes": optionalText(notes),
            "tags": .array(Self.parseTags(tagsText).map { JSONValue.string($0) }),
            "fields": .array(fieldValues)
        ])
        switch await call("item_add", params: params) {
        case .success(let result):
            setSuccess("已新增条目")
            let newID = intField("id", in: result)
            await refreshLocked(selectID: newID != 0 ? newID : nil)
        case .failure(let text):
            setError(text)
        }
    }

    /// 编辑元数据（Option 字段空值传 null）；返回是否保存成功。
    @discardableResult
    func updateItem(title: String, url: String?, username: String?, notes: String?, tagsText: String) async -> Bool {
        guard let id = detail?.id ?? selectedID else {
            setError("尚未选中条目")
            return false
        }
        busy = true
        defer { busy = false }
        let params: JSONValue = .object([
            "id_or_title": .string(String(id)),
            "title": .string(title.trimmingCharacters(in: .whitespacesAndNewlines)),
            "url": optionalText(url),
            "username": optionalText(username),
            "notes": optionalText(notes),
            "tags": .array(Self.parseTags(tagsText).map { JSONValue.string($0) })
        ])
        switch await call("item_update", params: params) {
        case .success:
            setSuccess("已保存修改")
            await refreshLocked(selectID: id)
            return true
        case .failure(let text):
            setError(text)
            return false
        }
    }

    /// 设置（新增或覆盖）单个字段值。
    func setField(name: String, value: String) async {
        guard let id = detail?.id ?? selectedID else {
            setError("尚未选中条目")
            return
        }
        busy = true
        defer { busy = false }
        let params: JSONValue = .object([
            "id_or_title": .string(String(id)),
            "name": .string(name),
            "value": .string(value)
        ])
        switch await call("item_set_field", params: params) {
        case .success:
            setSuccess("已更新字段 \(name)")
            await fetchDetailLocked(id: id)
        case .failure(let text):
            setError(text)
        }
    }

    /// 删除单个字段（守护进程 item_remove_field，清单中已声明；二次确认由 UI 层负责）。
    func removeField(name: String) async {
        guard let id = detail?.id ?? selectedID else {
            setError("尚未选中条目")
            return
        }
        busy = true
        defer { busy = false }
        let params: JSONValue = .object([
            "id_or_title": .string(String(id)),
            "name": .string(name)
        ])
        switch await call("item_remove_field", params: params) {
        case .success:
            setSuccess("已删除字段 \(name)")
            await fetchDetailLocked(id: id)
        case .failure(let text):
            setError(text)
        }
    }

    func removeItem() async {
        guard let id = detail?.id ?? selectedID else {
            setError("尚未选中条目")
            return
        }
        busy = true
        defer { busy = false }
        let params: JSONValue = .object(["id_or_title": .string(String(id))])
        switch await call("item_remove", params: params) {
        case .success:
            setSuccess("已删除条目")
            await refreshLocked()
        case .failure(let text):
            setError(text)
        }
    }

    /// 创建新保险库（静态建库于后台任务，随后开桥并刷新）。
    func createVault() async {
        guard let instance else {
            setError("插件实例已释放")
            return
        }
        busy = true
        defer { busy = false }
        let vaultPath = instance.uiVaultPath
        let outcome: Result<Void, PassVaultUIError> = await Task.detached(priority: .userInitiated) {
            do {
                try PassVaultPaths.ensureDirectory()
                try PassVaultBridge.createVault(path: vaultPath)
                return .success(())
            } catch let error as PassVaultBridgeError {
                return .failure(PassVaultUIError(message: error.description))
            } catch {
                return .failure(PassVaultUIError(message: "\(error)"))
            }
        }.value
        switch outcome {
        case .failure(let error):
            setError(error.message)
        case .success:
            do {
                try instance.openBridgeAfterSetup()
                needsSetup = false
                setSuccess("保险库已创建")
                await refreshLocked()
            } catch let error as PassVaultBridgeError {
                setError(error.description)
            } catch {
                setError("\(error)")
            }
        }
    }

    /// 以配对码加入同步网格（后台任务；进度行于返回后整批显示）。成功返回 true 供 UI 清空配对码输入。
    func joinMesh(code: String, deviceName: String) async -> Bool {
        guard let instance else {
            setError("插件实例已释放")
            return false
        }
        busy = true
        defer { busy = false }
        joinProgress = []
        let vaultPath = instance.uiVaultPath
        let outcome: Result<[String], PassVaultUIError> = await Task.detached(priority: .userInitiated) {
            do {
                let lines = try PassVaultBridge.joinMesh(
                    vaultPath: vaultPath, code: code, deviceName: deviceName, timeoutSecs: 120)
                return .success(lines)
            } catch let error as PassVaultBridgeError {
                return .failure(PassVaultUIError(message: error.description))
            } catch {
                return .failure(PassVaultUIError(message: "\(error)"))
            }
        }.value
        switch outcome {
        case .failure(let error):
            setError(error.message)
            return false
        case .success(let lines):
            joinProgress = lines
            do {
                try instance.openBridgeAfterSetup()
                needsSetup = false
                setSuccess("已加入同步网格")
                await refreshLocked()
                return true
            } catch let error as PassVaultBridgeError {
                setError(error.description)
            } catch {
                setError("\(error)")
            }
        }
        return false
    }

    func loadAudit() async {
        guard !needsSetup else { return }
        busy = true
        defer { busy = false }
        await loadAuditLocked()
    }

    private func loadAuditLocked() async {
        let params: JSONValue = .object(["limit": .number(.int(100))])
        switch await call("audit_tail", params: params) {
        case .success(let result):
            if let rows = decode([AuditRowDTO].self, from: result) {
                auditRows = rows
            } else {
                setError("解析审计日志失败")
            }
        case .failure(let text):
            setError(text)
        }
    }

    func loadPending() async {
        guard !needsSetup else { return }
        busy = true
        defer { busy = false }
        await loadPendingLocked()
    }

    private func loadPendingLocked() async {
        switch await call("pending_list", params: .object([:])) {
        case .success(let result):
            if let decoded = decode(PendingListDTO.self, from: result) {
                pendingList = decoded.requests
            } else {
                setError("解析待确认列表失败")
            }
        case .failure(let text):
            setError(text)
        }
    }

    /// 以确认口令批准一条 SSH 会话的待确认请求；返回是否成功（横幅据此收起展开态）。
    @discardableResult
    func approvePending(id: String, passphrase: String) async -> Bool {
        busy = true
        defer { busy = false }
        let params: JSONValue = .object([
            "request_id": .string(id),
            "passphrase": .string(passphrase)
        ])
        switch await call("approve_headless", params: params) {
        case .success:
            setSuccess("已批准请求")
            await loadPendingLocked()
            return true
        case .failure(let text):
            setError(text)
            return false
        }
    }

    func loadSync() async {
        guard !needsSetup else { return }
        busy = true
        defer { busy = false }
        await loadSyncLocked()
    }

    private func loadSyncLocked() async {
        switch await call("sync_status", params: .object([:])) {
        case .success(let result):
            if case .object(let dict) = result {
                syncStatus = dict
            } else {
                syncStatus = [:]
            }
            // 守护进程已无错误时清除本地 RPC 失败提示（恢复自动消失）。
            if syncStatus["error"] == nil || syncStatus["error"] == .null {
                syncNotice = nil
                syncNoticeDetail = nil
            }
        case .failure(let text):
            // 同步状态读不到只影响同步页提示，不弹全局错误打断保险库使用。
            if !locked { setSyncNotice(text) }
            return
        }
        // 双写中继列表（旧守护进程无此字段时按 relay_kind 合成单元素）。
        if let decoded = decode([RelayInfoDTO].self, from: syncStatus["relays"] ?? .null) {
            syncRelays = decoded
        } else if case .string(let kind) = syncStatus["relay_kind"] ?? .null {
            syncRelays = [RelayInfoDTO(index: 0, kind: kind, endpoint: nil, region: nil, bucket: nil, prefix: nil, virtualHostStyle: nil, path: nil)]
        } else {
            syncRelays = []
        }
        guard syncEnabled else {
            syncPeers = []
            syncRelays = []
            relayLagObjects = []
            return
        }
        // sync_status 已含 peers（同次 meta 拉取生成），优先直接解析；旧守护进程缺字段才走 sync_devices。
        if syncStatus["peers"] != nil, let decoded = decode(SyncDevicesDTO.self, from: .object(syncStatus)) {
            syncPeers = decoded.peers
            return
        }
        switch await call("sync_devices", params: .object([:])) {
        case .success(let result):
            if let decoded = decode(SyncDevicesDTO.self, from: result) {
                syncPeers = decoded.peers
            }
        case .failure(let text):
            if !locked { setSyncNotice(text) }
        }
    }

    /// 生成配对码（守护进程侧 Touch ID 审批；码含保险库密钥，只存内存态）。
    func generatePairingCode() async {
        busy = true
        defer { busy = false }
        switch await call("sync_code", params: .object([:])) {
        case .success(let result):
            if case .string(let code) = result["code"] ?? .null {
                generatedPairingCode = code
            }
            setSuccess("配对码已生成（等同密码，妥善保管）")
        case .failure(let text):
            setError(text)
        }
    }

    func clearPairingCode() {
        generatedPairingCode = nil
    }

    /// 多中继管理动作（双写 ADR-0010）：action = replace/add/remove 之一，
    /// 由视图组装；守护进程侧仍走 Touch ID 审批。
    func relayAction(_ action: JSONValue, successText: String = "中继配置已更新") async {
        busy = true
        defer { busy = false }
        switch await call("sync_relay_update", params: .object(["action": action])) {
        case .success:
            setSuccess(successText)
            await loadSyncLocked()
        case .failure(let text):
            setSyncNotice(text)
        }
    }

    /// 启用同步（relays 由视图按 kind 组装：fs 路径或 S3 字段 + 虚拟主机；
    /// 数组首项为主中继）。
    func enableSyncMulti(deviceName: String, relays: [JSONValue], pollSecs: Int64 = 300) async {
        busy = true
        defer { busy = false }
        let params: JSONValue = .object([
            "device_name": .string(deviceName),
            "relays": .array(relays),
            "poll_secs": .number(.int(max(5, pollSecs)))
        ])
        switch await call("sync_enable", params: params) {
        case .success:
            setSuccess("同步已启用")
            await loadSyncLocked()
        case .failure(let text):
            setSyncNotice(text)
        }
    }

    func syncNow() async {
        busy = true
        defer { busy = false }
        switch await call("sync_now", params: .object([:])) {
        case .success(let result):
            var text = "同步完成：拉取 \(intField("pulled_ops", in: result))，"
                + "推送 \(intField("pushed_ops", in: result))，应用 \(intField("applied", in: result))"
            let skipped = intField("skipped", in: result)
            if skipped > 0 { text += "，跳过 \(skipped)" }
            let renamed = intField("renamed_conflicts", in: result)
            if renamed > 0 { text += "，标题冲突改名 \(renamed)" }
            let gaps = intField("gaps", in: result)
            if gaps > 0 { text += "，警告：oplog 缺口 \(gaps)（见审计 sync.gap）" }
            let fetchErrors = intField("fetch_errors", in: result)
            if fetchErrors > 0 { text += "，警告：\(fetchErrors) 个中继对象加载失败（见审计 sync.fetch_error）" }
            if result["seq_reuse_detected"] == .bool(true) {
                text += "，警告：检测到 seq 复用（见审计 sync.seq_reuse）"
            }
            if result["rollback_detected"] == .bool(true) {
                text += "，警告：中继 meta 回滚已拦截（见审计 sync.rollback）"
            }
            // 双写滞后（ADR-0010）：本次周期对账后各中继仍缺的对象数。
            if case .array(let items) = result["relay_lag_objects"] ?? .null {
                relayLagObjects = items.compactMap {
                    if case .number(.int(let n)) = $0 { return Int(n) }
                    return nil
                }
            }
            if result["relay_degraded"] == .bool(true) {
                text += "，警告：部分中继滞后（见同步页双写状态）"
            }
            setSuccess(text)
            await loadSyncLocked()
        case .failure(let text):
            setSyncNotice(text)
        }
    }

    /// 撤销一台网格设备（Touch ID 由守护进程侧审批；对方本地副本保留）。
    func removeDevice(deviceID: String) async {
        busy = true
        defer { busy = false }
        let params: JSONValue = .object(["device_id": .string(deviceID)])
        switch await call("sync_device_remove", params: params) {
        case .success:
            setSuccess("已撤销设备")
            await loadSyncLocked()
        case .failure(let text):
            setSyncNotice(text)
        }
    }

    func disableSync() async {
        busy = true
        defer { busy = false }
        switch await call("sync_disable", params: .object([:])) {
        case .success:
            setSuccess("同步已停用")
            await loadSyncLocked()
        case .failure(let text):
            setSyncNotice(text)
        }
    }
}

extension PassVaultViewModel {
    /// 只更新备注：其余元数据取当前详情经 updateItem 原样带回（标签走逗号文本往返，
    /// 与编辑元数据弹框同一口径）；供就地编辑/大编辑器保存后决定是否退出编辑态。
    @discardableResult
    func updateNotes(_ notes: String?) async -> Bool {
        guard let current = detail else {
            setError("尚未选中条目")
            return false
        }
        return await updateItem(
            title: current.title, url: current.url, username: current.username,
            notes: notes, tagsText: current.tags.joined(separator: ", "))
    }
}
