/// 区分功能开关、系统权限和监听运行状态，避免把权限状态当作实际可用状态。
/// 置于 Shared 层：权限设置页与滚动插件设置页共用同一状态模型。
struct InputMonitorStatus: Equatable {
    let tapActive: Bool
    var enabled = true
    var accessibility = true
    var creationFailed = false

    var isReady: Bool { enabled && accessibility && tapActive }

    var title: String {
        if !enabled { return "鼠标增强已关闭" }
        if !accessibility { return "输入监听等待辅助功能授权" }
        if tapActive { return "输入监听已启用" }
        return creationFailed ? "输入监听启用失败" : "输入监听未启用"
    }

    var footer: String? {
        if !enabled { return "请先在概览中启用“鼠标与滚动”。" }
        if !accessibility { return "请先授予辅助功能权限，再重新启用输入监听。" }
        if tapActive { return nil }
        return "滚动增强与按键绑定当前不可用。请重新启用输入监听；若仍失败，请检查系统权限或重新打开 MacTool。"
    }

    var symbol: String {
        if !enabled { return "pause.circle" }
        return isReady ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
    }
}
