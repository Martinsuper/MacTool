import Foundation
import PluginSDK

/// PassVault FFI 桥接错误：远程业务错误、打开失败、响应损坏与句柄已关闭。
public enum PassVaultBridgeError: Error, Sendable, CustomStringConvertible {
    /// pv-ipc Response 的 ok=false，携带其 error 文本。
    case remote(String)
    /// pv_open 返回空句柄，携带 pv_take_last_error 的消息。
    case openFailed(String)
    /// C 层返回无法解析或结构不符合契约的 JSON。
    case invalidResponse(String)
    /// 桥接已 close 后继续调用。
    case closedHandle

    public var description: String {
        switch self {
        case .remote(let message): return "PassVault 远程错误：\(message)"
        case .openFailed(let message): return "无法打开保险库：\(message)"
        case .invalidResponse(let detail): return "PassVault 响应无效：\(detail)"
        case .closedHandle: return "PassVault 桥接句柄已关闭"
        }
    }
}

/// 应用内弹窗审批请求（agent 经 MCP `resolve` 披露口令时由 Rust 侧登记）。
/// 结构化字段由 Rust 注册表从披露 reason 解析（field/title/destination/caller/
/// clearAfterSecs），解析不出时为 nil，UI 回退展示 reason 原文；
/// remainingSecs 为距超时（120 秒）剩余秒数，注册表恒定提供。
public struct PopupApprovalInfo: Identifiable {
    public let id: String
    public let reason: String
    public let fieldName: String?
    public let itemTitle: String?
    public let destination: String?
    public let caller: String?
    public let clearAfterSecs: Int64?
    public let remainingSecs: Int64?
    /// 审批总超时秒数（注册表恒定下发，供 UI 计算剩余比例；缺失时回退 120）。
    public let timeoutSecs: Int64?
}

/// pv_ffi 的 Swift 封装。C ABI 签名以 Bridge/pv_ffi.h 为准。
/// pv_dispatch 可能长时间阻塞（Touch ID），调用方应从后台线程调用；
/// 内部锁保证 dispatch 与 close 不竞态：close 会等待在途分发返回。
public final class PassVaultBridge: @unchecked Sendable {
    private var handle: OpaquePointer?
    private let lock = NSLock()

    private init(handle: OpaquePointer?) {
        self.handle = handle
    }

    deinit {
        close()
    }

    /// 打开已存在的保险库；失败时抛出携带 pv_take_last_error 消息的 openFailed。
    public static func open(vaultPath: String, socketPath: String?) throws -> PassVaultBridge {
        let handle: OpaquePointer? = vaultPath.withCString { vault in
            if let socketPath {
                return socketPath.withCString { socket in
                    pv_open(vault, socket)
                }
            }
            return pv_open(vault, nil)
        }
        guard let handle else {
            throw PassVaultBridgeError.openFailed(takeLastError())
        }
        return PassVaultBridge(handle: handle)
    }

    /// 分发一条 pv-ipc 请求并返回其 result；ok=false 时抛出 remote 错误。
    /// 同步阻塞至 C 层返回，禁止在 MainActor 上直接调用。
    public func dispatch(method: String, params: JSONValue) throws -> JSONValue {
        lock.lock()
        defer { lock.unlock() }
        guard let handle else { throw PassVaultBridgeError.closedHandle }
        let request: JSONValue = .object([
            "id": .number(.int(1)),
            "method": .string(method),
            "params": params
        ])
        let requestJSON = StrictJSON.encodeString(request)
        let raw = requestJSON.withCString { pv_dispatch(handle, $0) }
        let responseJSON = try Self.takeOwnedString(raw)
        let response: JSONValue
        do {
            response = try StrictJSON.parse(responseJSON)
        } catch {
            throw PassVaultBridgeError.invalidResponse("响应不是合法 JSON：\(error)")
        }
        guard case .object = response else {
            throw PassVaultBridgeError.invalidResponse("响应不是 JSON 对象")
        }
        guard response["ok"] == .bool(true) else {
            throw PassVaultBridgeError.remote(Self.errorMessage(in: response))
        }
        return response["result"] ?? .null
    }

    /// 关闭句柄；重复调用无副作用。会等待在途 dispatch 返回。
    public func close() {
        lock.lock()
        defer { lock.unlock() }
        guard let handle else { return }
        self.handle = nil
        pv_close(handle)
    }

    /// 新建保险库；C 层返回 ok=false 时抛出 remote 错误。
    public static func createVault(path: String) throws {
        let raw = path.withCString { pv_create_vault($0) }
        let response = try parseOwnedJSON(raw)
        guard response["ok"] == .bool(true) else {
            throw PassVaultBridgeError.remote(errorMessage(in: response))
        }
    }

    /// 以配对码加入同步网格，返回进度行；调用方应从后台线程调用。
    /// 默认超时与引擎旧授权路径的等待上限一致（600 秒；直连路径含全量首拉）。
    public static func joinMesh(vaultPath: String, code: String, deviceName: String,
                                timeoutSecs: UInt64 = 600) throws -> [String] {
        let raw = vaultPath.withCString { vault in
            code.withCString { codePtr in
                deviceName.withCString { namePtr in
                    pv_join_mesh(vault, codePtr, namePtr, timeoutSecs)
                }
            }
        }
        let response = try parseOwnedJSON(raw)
        guard response["ok"] == .bool(true) else {
            throw PassVaultBridgeError.remote(errorMessage(in: response))
        }
        guard let progress = response["progress"], case .array(let items) = progress else { return [] }
        return items.compactMap {
            if case .string(let line) = $0 { return line }
            return nil
        }
    }

    /// 拉取待审批的弹窗请求列表（静态 C API，不走 dispatch 锁 —
    /// resolve 的 pv_dispatch 正阻塞在等待上时 UI 仍可查询与应答）。
    public static func listApprovals() -> [PopupApprovalInfo] {
        let raw = pv_approval_list()
        guard let text = try? takeOwnedString(raw),
              let parsed = try? StrictJSON.parse(text),
              case .array(let items) = parsed else { return [] }
        return items.compactMap { item in
            guard case .object(let dict) = item,
                  case .string(let id) = dict["id"] ?? .null,
                  case .string(let reason) = dict["reason"] ?? .null else { return nil }
            func stringField(_ key: String) -> String? {
                if case .string(let value) = dict[key] ?? .null { return value }
                return nil
            }
            func intField(_ key: String) -> Int64? {
                if case .number(let number) = dict[key] ?? .null { return number.intValue }
                return nil
            }
            return PopupApprovalInfo(
                id: id, reason: reason,
                fieldName: stringField("field"),
                itemTitle: stringField("title"),
                destination: stringField("destination"),
                caller: stringField("caller"),
                clearAfterSecs: intField("clear_after_secs"),
                remainingSecs: intField("remaining_secs"),
                timeoutSecs: intField("timeout_secs"))
        }
    }

    /// 应答一条弹窗审批：批准后守护进程继续投放，拒绝则终止该次披露。
    /// 返回该 id 当时是否仍在等待应答。
    @discardableResult
    public static func completeApproval(id: String, approved: Bool) -> Bool {
        id.withCString { pv_approval_complete($0, approved ? 1 : 0) == 1 }
    }

    // MARK: - C 字符串/JSON 辅助

    /// 拷贝 C 拥有的字符串后立即释放，空指针按 invalidResponse 处理。
    private static func takeOwnedString(_ raw: UnsafeMutablePointer<CChar>?) throws -> String {
        guard let raw else {
            throw PassVaultBridgeError.invalidResponse("C 层返回空字符串")
        }
        defer { pv_free_string(raw) }
        return String(cString: raw)
    }

    private static func parseOwnedJSON(_ raw: UnsafeMutablePointer<CChar>?) throws -> JSONValue {
        let json = try takeOwnedString(raw)
        do {
            return try StrictJSON.parse(json)
        } catch {
            throw PassVaultBridgeError.invalidResponse("响应不是合法 JSON：\(error)")
        }
    }

    private static func takeLastError() -> String {
        guard let raw = pv_take_last_error() else { return "未知错误" }
        defer { pv_free_string(raw) }
        let message = String(cString: raw)
        return message.isEmpty ? "未知错误" : message
    }

    private static func errorMessage(in response: JSONValue) -> String {
        guard let error = response["error"] else { return "未知远程错误" }
        if case .string(let message) = error { return message }
        return StrictJSON.encodeString(error)
    }
}
