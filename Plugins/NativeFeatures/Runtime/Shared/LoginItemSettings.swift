import ServiceManagement
import SwiftUI

struct LoginItemSettings: View {
    @State private var status = SMAppService.mainApp.status
    @State private var problem: String?

    var body: some View {
        Toggle("登录时启动 MacTool", isOn: Binding(
            get: { status == .enabled || status == .requiresApproval },
            set: { enabled in
                do {
                    if enabled { try SMAppService.mainApp.register() }
                    else { try SMAppService.mainApp.unregister() }
                } catch { problem = error.localizedDescription }
                status = SMAppService.mainApp.status
            }
        ))
        .toggleStyle(.switch)
        if status == .requiresApproval {
            Button("打开登录项设置…") { SMAppService.openSystemSettingsLoginItems() }
        }
        if let problem { Text(problem).font(.caption).foregroundStyle(.red) }
    }
}
