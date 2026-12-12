# PassVault 插件（MacToolPassVaultPlugin）

独立 `.app` 进程的原生插件，与 NativeFeatures 四个插件同构：清单、进程协议、
命令分发与窗口入口已接通。命令经 `Bridge/pv_ffi.h` 的 C ABI 转发到 Rust 核心
`pv-service`（插件进程即保险库的唯一持库进程，并兼任 `pwbd.sock` 监听，
包内 Resources/pwb 供 agent 的 MCP 与 CLI 接入）。

构建与打包：`Scripts/build-passvault-plugin.sh` —— 先在 passvault 仓库构建
`pv-ffi` 静态库与 `pwb`（arm64 + x86_64，lipo 通用）放入 `Lib/`（gitignore），
再构建 Swift 插件并用 MacToolPluginTool 打成
`dist/passvault-plugin/passvault.mactool-plugin.zip`。核心源码在同级目录的
`passvault` 仓库（可用 `PASSVAULT_DIR` 覆盖路径）。

数据：插件数据目录 `~/Library/Application Support/MacTool-Data/plugins/com.mactool.feature.passvault/`；旧版独立保险库位于 `~/Library/Application Support/passvault/`，首次激活仅复制不移动（含 vault.db、policy.json、sync.json、approve.json）。

当前状态：SwiftUI 主窗口已实现（顶部四标签：保险库列表/详情双栏、字段复制与设值、新增与编辑、审计、同步状态与设备授权/撤销、同步中继更新、设置页 MCP 配置、首次建库与配对加入；待确认改标签栏下方横幅就地批准（无头口令可存钥匙串一键批准），agent 披露口令（MCP `resolve`，approval=popup）走应用内弹窗点击授权、窗口关闭时自动唤出，approval=headless 则走终端 `pwb approve`；标签筛选走搜索框，支持全局快捷键唤出/隐藏窗口（默认 ⌥⌘P，宿主插件管理页可改））。宿主命令的远程错误经 performForHost 映射为 invalidState 并保留原文。

Agent 安装、使用与排障（下载校验、宿主安装、源码构建、MCP 配置、工具红线）见 [AGENT-GUIDE.md](AGENT-GUIDE.md)。
