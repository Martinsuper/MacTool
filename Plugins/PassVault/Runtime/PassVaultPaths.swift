import Foundation

/// PassVault 插件私有数据目录与旧版 passvault 数据的单向迁移。
/// 迁移仅在目标 vault.db 不存在且旧 vault.db 存在时发生：
/// 复制文件（从不移动或删除旧数据），且永不覆盖目标已有文件。
enum PassVaultPaths {
    /// ~/Library/Application Support/MacTool-Data/plugins/com.mactool.feature.passvault
    static var directory: URL {
        applicationSupport
            .appendingPathComponent("MacTool-Data", isDirectory: true)
            .appendingPathComponent("plugins", isDirectory: true)
            .appendingPathComponent("com.mactool.feature.passvault", isDirectory: true)
    }

    static var vaultPath: URL { directory.appendingPathComponent("vault.db") }

    /// Unix socket 路径。macOS 的 sun_path 上限为 104 字节（含结尾 NUL），
    /// 插件数据目录下的完整路径可能超限导致 bind 失败；超限时回退到旧版
    /// passvault 目录的短路径。socket 是运行时文件，不属于持久数据。
    static var socketPath: URL {
        let preferred = directory.appendingPathComponent("pwbd.sock")
        if preferred.path.utf8.count <= 100 {
            return preferred
        }
        return legacyDirectory.appendingPathComponent("pwbd.sock")
    }

    /// 宿主注入的稳定包目录（`packages/<插件ID>/current`，指向当前活动版本）：
    /// 激活器每次拉起进程时设置，插件升级后该路径不变。
    static var stablePackageDirectoryFromEnvironment: String? {
        ProcessInfo.processInfo.environment["MACTOOL_PLUGIN_PACKAGE_DIR"]
    }

    /// 旧版独立应用的数据目录：~/Library/Application Support/passvault
    static var legacyDirectory: URL {
        applicationSupport.appendingPathComponent("passvault", isDirectory: true)
    }

    private static var applicationSupport: URL {
        if let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            return url
        }
        return URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent("Library/Application Support", isDirectory: true)
    }

    @discardableResult
    static func ensureDirectory() throws -> URL {
        let dir = directory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                  attributes: [.posixPermissions: 0o700])
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        return dir
    }

    /// 数据文件权限收紧：vault.db/policy.json 含同步元数据，sync.json 含 S3 密钥，
    /// pwbd socket 限定属主可连。Rust 核心建文件时不保证 umask 收紧，由宿主侧补齐；
    /// vault.db 本身加密，0600 属纵深防御。每次打开保险库后调用（含 socket 创建后）。
    static func tightenPermissions() {
        let fm = FileManager.default
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        for name in ["vault.db", "policy.json", "sync.json", "approve.json"] {
            let path = directory.appendingPathComponent(name).path
            if fm.fileExists(atPath: path) {
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
            }
        }
        if fm.fileExists(atPath: socketPath.path) {
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: socketPath.path)
        }
    }

    static func migrateLegacyIfNeeded() throws {
        let fileManager = FileManager.default
        guard !fileManager.fileExists(atPath: vaultPath.path) else { return }
        let legacyVault = legacyDirectory.appendingPathComponent("vault.db")
        guard fileManager.fileExists(atPath: legacyVault.path) else { return }
        try ensureDirectory()
        for name in ["vault.db", "policy.json", "sync.json", "approve.json"] {
            let source = legacyDirectory.appendingPathComponent(name)
            let destination = directory.appendingPathComponent(name)
            guard fileManager.fileExists(atPath: source.path),
                  !fileManager.fileExists(atPath: destination.path) else { continue }
            try fileManager.copyItem(at: source, to: destination)
        }
    }
}
