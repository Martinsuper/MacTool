//
// HostMCPGatewaySettingsView.swift
// MacTool App · PluginPlatform（应用组装面，不引用任何业务 Controller）
//
// 宿主统一设置页「MCP 网关」页：呈现统一 MCP 网关的运行状态、AI 客户端
// 接入配置与已聚合工具列表。页面只经 ExtensionHostComposition 持有的
// mcpServer/mcpRegistry 读取实时状态，启停直接调用网关服务；客户端接入
// 命令与 JSON 配置由纯值快照 HostMCPGatewaySnapshot 计算生成（可独立单测）。
// 本文件属 App 接线层，允许导入 SwiftUI/AppKit 与平台模块。
//

import AppKit
import Foundation
import PluginKernel
import PluginSDK
import PluginUI
import SwiftUI

// MARK: - 网关纯值快照

/// 已聚合 MCP 工具摘要（纯值）：工具名、说明、归属插件与路由命令。
struct HostMCPToolSummary: Sendable, Equatable, Identifiable {
    /// 工具名（网关内唯一，冲突条目已被注册表排除）。
    let name: String
    /// 工具说明（清单声明）。
    let description: String
    /// 归属插件 ID。
    let pluginID: PluginID
    /// 归属插件显示名（目录清单 name，缺失时回退插件 ID）。
    let pluginName: String
    /// 路由到的插件命令 ID。
    let commandID: CommandID

    /// 列表身份（插件/命令/工具名复合，重复工具名也不会撞身份）。
    var id: String { "\(pluginID.rawValue)/\(commandID.rawValue)/\(name)" }

    init(
        name: String,
        description: String,
        pluginID: PluginID,
        pluginName: String,
        commandID: CommandID
    ) {
        self.name = name
        self.description = description
        self.pluginID = pluginID
        self.pluginName = pluginName
        self.commandID = commandID
    }
}

/// MCP 网关纯值快照：状态、socket 路径、工具聚合、冲突诊断与 CLI 代理路径。
/// 接入命令与 JSON 配置均为纯计算，可脱离平台实例独立单测。
struct HostMCPGatewaySnapshot: Sendable, Equatable {
    /// 网关是否正在监听。
    let isRunning: Bool
    /// 当前生效的 Unix Socket 路径。
    let socketPath: String
    /// 默认 Socket 路径（平台数据目录下 mcp.sock；CLI 代理缺省连接点）。
    let defaultSocketPath: String
    /// 已聚合工具（仅已启用插件、冲突先到保留后的胜出条目）。
    let tools: [HostMCPToolSummary]
    /// 工具名冲突诊断表（后到条目被拒绝，信息完整保留）。
    let conflicts: [MCPToolConflict]
    /// CLI 代理可执行文件路径（客户端配置的 command）。
    let cliExecutablePath: String

    init(
        isRunning: Bool,
        socketPath: String,
        defaultSocketPath: String,
        tools: [HostMCPToolSummary],
        conflicts: [MCPToolConflict],
        cliExecutablePath: String
    ) {
        self.isRunning = isRunning
        self.socketPath = socketPath
        self.defaultSocketPath = defaultSocketPath
        self.tools = tools
        self.conflicts = conflicts
        self.cliExecutablePath = cliExecutablePath
    }

    /// 从生产平台对象图捕获实时快照（注册表实时汇总已启用插件工具，
    /// 显示名按 catalog 清单补充；CLI 路径未传入时自动探测）。
    @MainActor
    static func capture(platform: ProductionPluginPlatform, cliExecutablePath: String? = nil) -> HostMCPGatewaySnapshot {
        let composition = platform.extensionHostComposition
        let server = composition.mcpServer
        let registry = composition.mcpRegistry
        let tools = registry.listTools().map { entry in
            HostMCPToolSummary(
                name: entry.name,
                description: entry.description,
                pluginID: entry.pluginID,
                pluginName: platform.catalog.manifest(for: entry.pluginID)?.name
                    ?? entry.pluginID.rawValue,
                commandID: entry.commandID
            )
        }
        return HostMCPGatewaySnapshot(
            isRunning: server.isRunning,
            socketPath: server.socketPath,
            defaultSocketPath: MCPGatewayServer.socketPath(dataDirectory: platform.platformDirectory),
            tools: tools,
            conflicts: registry.conflicts,
            cliExecutablePath: cliExecutablePath ?? resolveCLIExecutablePath()
        )
    }

    /// 探测 CLI 代理可执行文件：当前进程同目录 → 相邻位置的
    /// MacToolPluginTool（须可执行）；全部未命中回退 PATH 中的 mactool-plugin。
    static func resolveCLIExecutablePath() -> String {
        var directories: [URL] = []
        if let executableURL = Bundle.main.executableURL {
            directories.append(executableURL.deletingLastPathComponent())
        }
        if let firstArgument = CommandLine.arguments.first, !firstArgument.isEmpty {
            directories.append(URL(fileURLWithPath: firstArgument).deletingLastPathComponent())
        }
        directories.append(Bundle.main.bundleURL.deletingLastPathComponent())
        var expanded: [URL] = []
        for directory in directories {
            expanded.append(directory)
            expanded.append(directory.deletingLastPathComponent())
            expanded.append(directory.appendingPathComponent("Contents/MacOS", isDirectory: true))
        }
        for directory in expanded {
            let candidate = directory.appendingPathComponent("MacToolPluginTool")
            if FileManager.default.isExecutableFile(atPath: candidate.path) {
                return candidate.path
            }
        }
        return "mactool-plugin"
    }

    /// CLI 代理参数：默认 socket 时仅子命令；自定义 socket 时显式传入。
    var mcpArguments: [String] {
        socketPath == defaultSocketPath
            ? ["mcp"]
            : ["mcp", "--socket", socketPath]
    }

    /// Claude Code 一键接入命令（shell 安全引用路径与参数）。
    var claudeCodeCommand: String {
        let parts = ([cliExecutablePath] + mcpArguments).map(Self.shellQuoted)
        return "claude mcp add mactool -- " + parts.joined(separator: " ")
    }

    /// 通用客户端 JSON 配置（严格合法格式化 JSON，键排序确定性输出）。
    var clientConfigJSON: String {
        let object: [String: Any] = [
            "mcpServers": [
                "mactool": [
                    "command": cliExecutablePath,
                    "args": mcpArguments
                ] as [String: Any]
            ] as [String: Any]
        ]
        if let data = try? JSONSerialization.data(
            withJSONObject: object, options: [.prettyPrinted, .sortedKeys]
        ), let text = String(data: data, encoding: .utf8) {
            return text
        }
        // 回退路径同样生成合法 JSON（严格转义每个字符串）。
        let args = mcpArguments.map(Self.jsonString).joined(separator: ", ")
        return "{\n  \"mcpServers\": {\n    \"mactool\": {\n      \"command\": "
            + "\(Self.jsonString(cliExecutablePath)),\n      \"args\": [\(args)]\n    }\n  }\n}"
    }

    /// shell 单参数引用：ASCII 安全字符集外一律单引号包裹并转义内嵌单引号。
    private static func shellQuoted(_ value: String) -> String {
        let safeBytes = Set(
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_@%+=:,./".utf8
        )
        guard !value.isEmpty, value.utf8.allSatisfy(safeBytes.contains) else {
            return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
        return value
    }

    /// JSON 字符串字面量（回退生成路径的严格转义）。
    private static func jsonString(_ value: String) -> String {
        var escaped = ""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"": escaped += "\\\""
            case "\\": escaped += "\\\\"
            case "\n": escaped += "\\n"
            case "\r": escaped += "\\r"
            case "\t": escaped += "\\t"
            default:
                if scalar.value < 0x20 {
                    escaped += String(format: "\\u%04x", scalar.value)
                } else {
                    escaped.unicodeScalars.append(scalar)
                }
            }
        }
        return "\"" + escaped + "\""
    }
}

// MARK: - 网关设置页

/// 统一设置页「MCP 网关」页：网关状态与启停、AI 客户端接入配置、
/// 已聚合工具列表与冲突诊断。
struct HostMCPGatewaySettingsView: View {
    /// 平台对象图（经其 ExtensionHostComposition 读写网关实时状态）。
    let platform: ProductionPluginPlatform

    @State private var snapshot: HostMCPGatewaySnapshot?
    @State private var actionError: String?
    @State private var socketCopyFeedback: String?
    @State private var clientCopyFeedback: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: SettingsDesignMetrics.sectionSpacing) {
                SettingsDesignPageHeader(
                    symbol: "network",
                    title: "MCP 网关",
                    subtitle: "将已启用插件的工具统一暴露给 Claude Code、Cursor 等 AI 客户端。"
                ) {
                    Button { refresh() } label: {
                        Label("刷新", systemImage: "arrow.clockwise")
                    }
                    .controlSize(.small)
                    .accessibilityIdentifier("host-mcp-gateway-refresh")
                }
                if let snapshot {
                    statusCard(snapshot)
                    clientCard(snapshot)
                    toolsCard(snapshot)
                    if !snapshot.conflicts.isEmpty {
                        conflictsCard(snapshot)
                    }
                } else {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在读取网关状态…").foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 120)
                }
            }
            .padding(SettingsDesignMetrics.pagePadding)
            .frame(maxWidth: 760, alignment: .leading)
        }
        .task { refresh() }
    }

    /// 重新捕获实时快照（工具聚合随插件启停实时变化）。
    private func refresh() {
        snapshot = HostMCPGatewaySnapshot.capture(platform: platform)
    }

    /// 启动/停止网关：直接调用 mcpServer.start()/stop()，失败呈现类别信息。
    private func toggleGateway() {
        let mcpServer = platform.extensionHostComposition.mcpServer
        if mcpServer.isRunning {
            mcpServer.stop()
            actionError = nil
        } else {
            do {
                try mcpServer.start()
                actionError = nil
            } catch {
                actionError = "网关启动失败：\(error)"
            }
        }
        refresh()
    }

    /// 复制文本到系统剪贴板（反馈文案由调用方登记到对应卡片）。
    private func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        _ = NSPasteboard.general.setString(text, forType: .string)
    }

    // MARK: 卡片

    /// 网关状态卡：运行徽标、启停按钮、socket 路径与复制、错误反馈。
    private func statusCard(_ snapshot: HostMCPGatewaySnapshot) -> some View {
        SettingsDesignSectionCard(title: "网关状态") {
            HStack(spacing: 10) {
                SettingsDesignStatusBadge(
                    snapshot.isRunning ? "运行中" : "已停止",
                    tone: snapshot.isRunning ? .good : .neutral
                )
                Text("已聚合 \(snapshot.tools.count) 个 MCP 工具")
                    .font(.callout).foregroundStyle(.secondary)
                Spacer(minLength: 8)
                if snapshot.isRunning {
                    Button("停止网关", role: .destructive) { toggleGateway() }
                        .controlSize(.small)
                        .accessibilityIdentifier("host-mcp-gateway-stop")
                } else {
                    Button("启动网关") { toggleGateway() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .accessibilityIdentifier("host-mcp-gateway-start")
                }
                Button("刷新") { refresh() }
                    .controlSize(.small)
                    .accessibilityIdentifier("host-mcp-gateway-refresh-card")
            }
            HStack(spacing: 8) {
                Text("Socket 路径").foregroundStyle(.secondary)
                Text(snapshot.socketPath)
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                Spacer(minLength: 8)
                Button("复制") {
                    copyToPasteboard(snapshot.socketPath)
                    socketCopyFeedback = "Socket 路径已复制"
                }
                .controlSize(.small)
            }
            if snapshot.socketPath != snapshot.defaultSocketPath {
                Text("当前为自定义 Socket，客户端配置将显式传入 --socket。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Text("CLI 代理").foregroundStyle(.secondary)
                Text(snapshot.cliExecutablePath)
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                    .lineLimit(1)
            }
            if let socketCopyFeedback {
                Text(socketCopyFeedback).font(.caption).foregroundStyle(.secondary)
            }
            if let actionError {
                Label(actionError, systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityIdentifier("host-mcp-gateway-status")
    }

    /// AI 客户端接入卡：Claude Code 命令与通用 JSON 配置，均可一键复制。
    private func clientCard(_ snapshot: HostMCPGatewaySnapshot) -> some View {
        SettingsDesignSectionCard(title: "AI 客户端接入") {
            Text("Claude Code").font(.callout.weight(.semibold))
            codeBlock(snapshot.claudeCodeCommand)
            HStack(spacing: 8) {
                Button("复制命令") {
                    copyToPasteboard(snapshot.claudeCodeCommand)
                    clientCopyFeedback = "Claude Code 命令已复制"
                }
                .controlSize(.small)
                .accessibilityIdentifier("host-mcp-gateway-copy-command")
                if let clientCopyFeedback {
                    Text(clientCopyFeedback).font(.caption).foregroundStyle(.secondary)
                }
            }
            Text("Cursor / Claude Desktop / Codex").font(.callout.weight(.semibold))
            Text("将以下 JSON 合并到客户端的 MCP 配置中（mcpServers）。")
                .font(.caption).foregroundStyle(.secondary)
            codeBlock(snapshot.clientConfigJSON)
            Button("复制 JSON 配置") {
                copyToPasteboard(snapshot.clientConfigJSON)
                clientCopyFeedback = "客户端 JSON 配置已复制"
            }
            .controlSize(.small)
            .accessibilityIdentifier("host-mcp-gateway-copy-config")
        }
        .accessibilityIdentifier("host-mcp-gateway-client")
    }

    /// 等宽代码块（接入命令/配置预览）。
    private func codeBlock(_ text: String) -> some View {
        Text(text)
            .font(.system(.body, design: .monospaced))
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(
                Color(nsColor: .textBackgroundColor),
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor).opacity(0.45), lineWidth: 0.5)
            }
    }

    /// 已聚合工具列表卡：按工具名、归属插件、路由命令与说明展示。
    private func toolsCard(_ snapshot: HostMCPGatewaySnapshot) -> some View {
        SettingsDesignSectionCard(title: "已聚合 MCP 工具") {
            if snapshot.tools.isEmpty {
                SettingsDesignEmptyState(
                    symbol: "network",
                    title: "尚未聚合任何 MCP 工具",
                    message: "安装并启用带有 MCP 工具（mcpTools）的插件后，其工具将在这里列出。"
                )
            } else {
                ForEach(snapshot.tools) { tool in
                    toolRow(tool)
                    if tool.id != snapshot.tools.last?.id {
                        Divider().opacity(0.6)
                    }
                }
            }
        }
        .accessibilityIdentifier("host-mcp-gateway-tools")
    }

    /// 单条工具行：工具名 + 插件名徽标 + 插件 ID/命令 ID + 说明。
    private func toolRow(_ tool: HostMCPToolSummary) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Text(tool.name)
                    .font(.system(.body, design: .monospaced).weight(.semibold))
                Spacer(minLength: 8)
                SettingsDesignStatusBadge(tool.pluginName, tone: .neutral)
            }
            Text("\(tool.pluginID.rawValue) · \(tool.commandID.rawValue)")
                .font(.caption).foregroundStyle(.secondary)
                .textSelection(.enabled)
            if !tool.description.isEmpty {
                Text(tool.description)
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
    }

    /// 工具名冲突诊断卡（仅存在冲突时显示）：先到保留、后到被拒绝。
    private func conflictsCard(_ snapshot: HostMCPGatewaySnapshot) -> some View {
        SettingsDesignSectionCard(title: "工具名冲突诊断", isDanger: true) {
            Text("多个已启用插件声明了同名工具。先到插件的工具保留在网关中，"
                + "被拒绝的条目不会出现在工具列表，请改名或停用冲突插件。")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(Array(snapshot.conflicts.enumerated()), id: \.offset) { _, conflict in
                VStack(alignment: .leading, spacing: 2) {
                    Text(conflict.toolName)
                        .font(.system(.body, design: .monospaced).weight(.semibold))
                    Text("保留：\(conflict.keptPluginID.rawValue)（\(conflict.keptCommandID.rawValue)）")
                        .font(.callout)
                    Text("冲突：\(conflictingDescription(conflict))")
                        .font(.callout).foregroundStyle(.orange)
                }
            }
        }
        .accessibilityIdentifier("host-mcp-gateway-conflicts")
    }

    /// 冲突条目文案（被拒绝插件与命令）。
    private func conflictingDescription(_ conflict: MCPToolConflict) -> String {
        "\(conflict.conflictingPluginID.rawValue)（\(conflict.conflictingCommandID.rawValue)）"
    }
}
