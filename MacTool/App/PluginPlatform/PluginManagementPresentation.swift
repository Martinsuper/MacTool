import PluginSDK
import PluginUI

extension PluginManagementEntry {
    var statusText: String {
        if isActivated { return "运行中" }
        if !hasManagementRecord { return "已卸载 · 数据已保留" }
        if !healthLabel.canActivate { return "需要处理" }
        return enabledIntent ? "待启动" : "已停用"
    }

    var symbol: String {
        let capabilities = Set(declaredCapabilities.map(\.rawValue))
        if capabilities.contains("screen.capture") { return "viewfinder" }
        if capabilities.contains("applications.activate") { return "square.grid.2x2" }
        if capabilities.contains("input.listen") { return "computermouse" }
        if capabilities.contains("clipboard.read") { return "doc.on.clipboard" }
        return "puzzlepiece.extension"
    }

    var trustText: String {
        switch trustLabel {
        case .unknown: return "尚未验证发布者身份"
        case .trusted: return "发布者已验证"
        case .unsignedDevelopment: return "未经发布者签名（本地开发包）"
        case .confirmationRequired: return "需要确认来源"
        case .rejected: return "来源未获信任"
        }
    }

    var healthText: String {
        switch healthLabel {
        case .unknown: return "尚无运行健康报告"
        case .healthy: return "运行检查正常"
        case .pausedCrashLoop: return "多次异常退出，已暂停。请检查插件或更新版本。"
        case .quarantinedNativeResidual: return "插件残留已隔离，请重启 MacTool 后重试。"
        }
    }
}

extension PluginManagementErrorCategory {
    var explanation: String {
        switch self {
        case .permissionDenied: return "未获得所需授权。请确认插件来源与权限后重新启用。"
        case .dependencyUnavailable: return "缺少可用的依赖插件或服务。请先安装并启用依赖。"
        case .deadlineExceeded: return "插件响应超时。请重试；若持续发生，请停用并检查插件。"
        case .cancelled: return "操作已取消，尚未完成。"
        case .quotaExceeded: return "插件包或操作超出限制。请检查文件大小与可用空间。"
        case .resourceExpired, .staleGeneration: return "插件状态已变化。请刷新列表后重试。"
        case .revisionConflict: return "配置已被其他操作修改。请刷新后重试。"
        case .outcomeUnknown: return "暂时无法确认操作结果。请先刷新列表，避免重复操作。"
        case .invalidState: return "当前状态无法完成操作。请检查插件包是否完整、是否已安装，或刷新后重试。"
        case .businessFailure: return "插件未能完成操作。请检查插件配置后重试。"
        case .unknown: return "操作未完成。请检查文件是否可读、磁盘空间是否充足，然后重试。"
        }
    }
}

func capabilityTitle(_ id: CapabilityID) -> String {
    // StandardCapabilityID.all 全部 28 项标准能力 + 5 项遗留能力中文标题。
    let names = [
        "clipboard.read": "读取剪贴板", "clipboard.write": "写入剪贴板",
        "ui.hud": "显示悬浮提示", "ui.toast": "显示通知提示",
        "ui.view.render": "渲染交互视图", "ui.view.update": "更新交互视图",
        "ui.webview.open": "打开托管网页窗口", "ui.webview.post-message": "向网页窗口发送消息",
        "ui.webview.close": "关闭托管网页窗口", "ui.approval.request": "请求用户审批",
        "ui.dialog.open-file": "打开文件选择对话框", "ui.dialog.save-file": "打开保存文件对话框",
        "network.egress": "访问网络服务", "file.read": "读取文件", "file.write": "保存文件",
        "storage.kv.get": "读取键值存储", "storage.kv.set": "写入键值存储",
        "storage.kv.delete": "删除键值存储项", "storage.kv.list": "列举键值存储",
        "secrets.get": "读取钥匙串凭据", "secrets.set": "保存钥匙串凭据",
        "secrets.delete": "删除钥匙串凭据", "auth.biometric": "请求生物识别验证",
        "system.open": "通过系统打开目标", "system.frontmost-app": "读取前置应用",
        "system.selected-text": "读取选中文本", "status-bar.update": "更新状态栏",
        "process.exec": "执行本地程序",
        // 遗留能力（原生插件在用，保留既有中文口径）。
        "input.listen": "监听键鼠输入", "input.post": "模拟输入与粘贴",
        "screen.capture": "截取屏幕", "applications.enumerate": "读取应用列表",
        "applications.activate": "启动与切换应用"
    ]
    return names[id.rawValue] ?? id.rawValue
}
