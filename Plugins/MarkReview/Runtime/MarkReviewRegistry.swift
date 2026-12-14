import Darwin
import Foundation

/// 注册表一条记录（文件级类型，避免嵌套深度告警）。
struct MarkReviewMCPRegistryInfo: Codable, Sendable {
    /// 进程 PID。
    var pid: Int32
    /// 登记时刻（Unix 秒）。
    var startedAt: Int
    /// 可执行文件路径。
    var exe: String

    enum CodingKeys: String, CodingKey {
        case pid
        case startedAt = "started_at"
        case exe
    }
}

/// MCP 进程注册表（`~/.mark-review/mcp/<pid>.json`，与旧版格式对等）：
/// MCP 转发器进程启动时登记自身 PID（顺带清理残留），正常退出时注销；
/// GUI 启动时清理已死进程残留，GUI 退出时终止表内仍存活的 MCP 进程。
enum MarkReviewMCPRegistry {
    /// 注册表目录（与 server.json 同级）。
    static var directory: URL {
        MarkReviewPaths.markReviewDirectory.appendingPathComponent("mcp", isDirectory: true)
    }

    private static func fileURL(for pid: Int32) -> URL {
        directory.appendingPathComponent("\(pid).json")
    }

    /// 登记当前进程（MCP 转发器启动时调用）。
    static func register() {
        pruneStale()
        let info = MarkReviewMCPRegistryInfo(
            pid: Darwin.getpid(),
            startedAt: Int(Date().timeIntervalSince1970),
            exe: Bundle.main.executablePath ?? ""
        )
        guard let data = try? JSONEncoder().encode(info) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: fileURL(for: info.pid), options: .atomic)
    }

    /// 注销当前进程（MCP 转发器正常退出时调用）。
    static func unregister() {
        try? FileManager.default.removeItem(at: fileURL(for: Darwin.getpid()))
    }

    /// 全部注册记录（无法解析的条目跳过）。
    static func allRecords() -> [MarkReviewMCPRegistryInfo] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.compactMap { url in
            guard let data = try? Data(contentsOf: url) else { return nil }
            return try? JSONDecoder().decode(MarkReviewMCPRegistryInfo.self, from: data)
        }
    }

    /// 进程存活探查（信号 0）。
    static func isAlive(_ pid: Int32) -> Bool {
        Darwin.kill(pid, 0) == 0
    }

    /// 清理已死进程的残留条目（不影响存活进程）。
    static func pruneStale() {
        for info in allRecords() where !isAlive(info.pid) {
            try? FileManager.default.removeItem(at: fileURL(for: info.pid))
        }
    }

    /// 终止表内仍存活的其他 MCP 进程（GUI 退出时调用）。
    /// 仅当记录的 exe 为本插件二进制时才发信号（PID 复用防护，m2）。
    static func terminateAll() {
        let selfPid = Darwin.getpid()
        for info in allRecords() where info.pid != selfPid && isAlive(info.pid)
            && info.exe.hasSuffix("MacToolMarkReviewPlugin") {
            Darwin.kill(info.pid, SIGTERM)
        }
    }
}

/// 本插件的本地数据路径（`~/.mark-review/`，与旧版数据目录兼容）。
enum MarkReviewPaths {
    /// 数据根目录。
    static var markReviewDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".mark-review", isDirectory: true)
    }

    /// HTTP 桥的 server.json（port/pid）。
    static var serverInfoURL: URL {
        markReviewDirectory.appendingPathComponent("server.json")
    }

    /// 窗口状态持久化文件（window-state.json）。
    static var windowStateURL: URL {
        markReviewDirectory.appendingPathComponent("window-state.json")
    }
}
