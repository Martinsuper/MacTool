import Darwin
import Foundation

/// 「一键复制诊断信息」的文本生成。
///
/// 文本构建保持为纯函数：版本、系统版本、权限状态和数据库体积都由调用方注入，
/// 便于单元测试固定输入与输出；真实取值集中在 `current` 系列属性里。
enum DiagnosticsReport {
  /// 生成可直接粘贴到反馈里的诊断文本。
  static func text(appVersion: String,
                   build: String,
                   macOSVersion: String,
                   accessibility: Bool,
                   inputMonitoring: Bool,
                   screenRecording: Bool,
                   clipboardDatabaseBytes: Int64,
                   generatedAt: Date = Date(),
                   timeZone: TimeZone = .current) -> String {
    let version = build.isEmpty ? appVersion : "\(appVersion) (\(build))"
    return [
      "MacTool 诊断信息",
      "生成时间：\(timestamp(generatedAt, timeZone: timeZone))",
      "App 版本：\(version)",
      "macOS 版本：\(macOSVersion)",
      "辅助功能：\(permissionLabel(accessibility))",
      "输入监控：\(permissionLabel(inputMonitoring))",
      "屏幕录制：\(permissionLabel(screenRecording))",
      "剪贴板数据库：\(sizeDescription(bytes: clipboardDatabaseBytes))"
    ].joined(separator: "\n")
  }

  /// 当前 App 的短版本号（MARKETING_VERSION）。
  static var currentAppVersion: String {
    Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
  }

  /// 当前 App 的构建号（CURRENT_PROJECT_VERSION）。
  static var currentBuild: String {
    Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
  }

  /// 系统版本，带上构建号（例如 `26.1 (25B5062e)`），便于按系统版本定位问题。
  static var currentMacOSVersion: String {
    let version = ProcessInfo.processInfo.operatingSystemVersion
    var text = "\(version.majorVersion).\(version.minorVersion)"
    if version.patchVersion > 0 { text += ".\(version.patchVersion)" }
    if let build = osBuild { text += " (\(build))" }
    return text
  }

  /// 字节数的固定格式（KB/MB 以 1024 进位），不依赖用户语言环境，便于比对与测试。
  static func sizeDescription(bytes: Int64) -> String {
    guard bytes > 0 else { return "0 B" }
    let units = ["B", "KB", "MB", "GB"]
    var value = Double(bytes)
    var unit = 0
    while value >= 1024, unit < units.count - 1 {
      value /= 1024
      unit += 1
    }
    if unit == 0 { return "\(Int64(value)) B" }
    return String(format: "%.1f %@", value, units[unit])
  }

  private static func permissionLabel(_ granted: Bool) -> String {
    granted ? "已授权" : "未授权"
  }

  private static func timestamp(_ date: Date, timeZone: TimeZone) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = timeZone
    formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return formatter.string(from: date)
  }

  private static var osBuild: String? {
    var size = 0
    guard sysctlbyname("kern.osversion", nil, &size, nil, 0) == 0, size > 0 else { return nil }
    var buffer = [CChar](repeating: 0, count: size)
    guard sysctlbyname("kern.osversion", &buffer, &size, nil, 0) == 0 else { return nil }
    return String(cString: buffer)
  }
}
