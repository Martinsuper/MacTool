import Foundation

/// 日志与应用支持目录。插件形态 stdout 专供 Content-Length 帧（实测：打包态对
/// stdout 的 freopen 会令 activate 后的 RPC 响应丢失、通道静默，故业务日志
/// 一律经 Log.line 写 stderr，打包态只把 stderr 重定向日志文件）；独立 App
/// 形态沿用同一改道结果，行为等价（stderr 的日志文件即原 client.log）。
enum Log {
    static let appSupportDir: URL = {
        // MacTool 插件形态：宿主注入 MACTOOL_PLUGIN_DATA_ROOT（plugins/<pluginID>/）；
        // 独立 App 形态未设此变量时保持原 AIVoice 目录。双形态共用同一份业务代码。
        if let root = ProcessInfo.processInfo.environment["MACTOOL_PLUGIN_DATA_ROOT"], !root.isEmpty {
            return URL(fileURLWithPath: root, isDirectory: true)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("AIVoice", isDirectory: true)
    }()

    static var logsDir: URL { appSupportDir.appendingPathComponent("logs", isDirectory: true) }
    static var configFile: URL { appSupportDir.appendingPathComponent("voice-config.json") }
    static var logFile: URL { logsDir.appendingPathComponent("client.log") }

    static let isBundled: Bool = {
        Bundle.main.bundlePath.hasSuffix(".app")
    }()

    /// 线程安全的本地时间戳（gettimeofday + localtime_r + strftime，单次取时无跨秒错位）。
    static func stamp() -> String {
        var tv = timeval()
        gettimeofday(&tv, nil)
        var epoch = tv.tv_sec
        var local = tm()
        localtime_r(&epoch, &local)
        var buf = [CChar](repeating: 0, count: 32)
        strftime(&buf, 32, "%m-%d %H:%M:%S", &local)
        let frac = Int(tv.tv_usec / 1000)
        return "\(String(cString: buf)).\(String(format: "%03d", frac))"
    }

    /// 带时间戳的日志行：写 stderr（打包态经 redirect 落 client.log；插件形态
    /// stdout 专供 RPC 帧，任何业务输出都不得进 stdout）。BLE/会话关键路径用它，
    /// 便于与设备端串口日志对时。
    static func line(_ message: String) {
        FileHandle.standardError.write(Data("[\(stamp())] \(message)\n".utf8))
    }

    /// 打包态调用：只把 stderr 重定向日志文件。stdout 绝不重定向——插件形态下
    /// 它承载 RPC Content-Length 帧；独立 App 形态业务输出已全部改道 Log.line，
    /// 不再需要 stdout 的 freopen。
    static func redirectStdoutIfBundled() {
        guard isBundled else { return }
        try? FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        rotateIfNeeded()
        let path = logFile.path
        if freopen(path, "a+", stderr) != nil {
            setvbuf(stderr, nil, _IOLBF, 0)
        }
        line("==== AI语音输入 启动 \(Date()) ====")
    }

    /// 超过 5MB 轮转为 .old
    private static func rotateIfNeeded() {
        let fm = FileManager.default
        guard let size = (try? fm.attributesOfItem(atPath: logFile.path))?[.size] as? Int, size > 5_000_000 else { return }
        let old = logsDir.appendingPathComponent("client.log.old")
        try? fm.removeItem(at: old)
        try? fm.moveItem(at: logFile, to: old)
    }
}
