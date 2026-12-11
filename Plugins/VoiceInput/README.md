# VoiceInput 插件（VoiceInputPlugin）

把 `voice-input-ble` 的 Swift 原生伴侣能力做成 MacTool 的独立原生插件包，由宿主的插件管理完成安装与启停。插件 ID `com.folo.voiceinput`。完整方案与 16 项审查决议见仓库 `docs/voice-input-plugin-plan.md`。

本插件原在 ai-passport 仓库 `voice-input-ble/mactool-plugin/` 独立成工程（镜像引用宿主 target），2026-12-11 迁入本仓库与 PassVault 同构管理：宿主单一 Xcode 工程内的 `VoiceInputPlugin` target、根目录 `VoiceInputPlatformTests`、构建脚本 `Scripts/build-voiceinput-plugin.sh`。固件本体与 BLE 协议仍在 ai-passport 仓库。

## 结构

| 目录 | 内容 |
| --- | --- |
| `Runner/` | 进程入口（`--print-manifest` 短路、fd 备份、RPC 装配）与插件实例（生命周期、面板窗口、双跑检测） |
| `Contracts/` | 插件清单生成（ID、版本、命令集、能力声明），打包脚本经 `--print-manifest` 取清单 |
| `Runtime/` | 业务与 UI：BLE 链路、语音帧、快捷键注入、密码填充、AI 额度探测、设置窗口各页 |
| `Scripts/rpc_smoke.py` | 假宿主冒烟（initialize → activate → open → 关 stdin），默认指向 `dist/voiceinput-plugin/` 产物，可传路径参数覆盖 |

## 构建与打包

```bash
Scripts/build-voiceinput-plugin.sh                # Release 通用二进制（默认）
Scripts/build-voiceinput-plugin.sh --debug        # Debug arm64 快速验证
Scripts/build-voiceinput-plugin.sh --output DIR   # 指定产物目录（默认 dist/voiceinput-plugin）
```

产物为 `voiceinput.mactool-plugin/` 与同名 `.zip`，在 MacTool 菜单栏「插件管理… → 安装插件…」中选择该 ZIP 安装。脚本流程与 `Scripts/build-passvault-plugin.sh` 一致：xcodegen 生成工程 → 构建插件与 `MacToolPluginTool`（同工程同次构建，不复用旧工具二进制）→ `--print-manifest` → `validate` / `package` / `verify`。

## 测试

进程内装配测试在仓库根 `VoiceInputPlatformTests/`，以临时平台目录驱动宿主的 `PluginManagementStore` 与 `PluginMenuSnapshotBuilder`，断言启用/停用两种意图下的菜单快照行为（XCUITest 点状态栏图标经实测枚举不到生产宿主的 `NSStatusItem`，改走此层）：

```bash
xcodebuild -project MacTool.xcodeproj -scheme VoiceInputPlugin \
  -configuration Debug -destination 'platform=macOS' \
  -derivedDataPath build/VoiceInputPlugin test
```

## 已知约束

- `--print-manifest` 必须在任何日志初始化之前短路返回（stdout 只允许 Content-Length 帧与清单JSON）；业务日志全量走 `Log.line` 写 stderr，打包态 redirect 只重定向 stderr——业务 `print` 对 stdout 的 freopen 实测会令 activate 后 RPC 通道静默（见方案文档实测记录）。
- TCC 蓝牙弹窗的 responsible process 归属宿主：宿主以 `Foundation.Process` 直接拉起入口二进制，蓝牙用途描述声明在宿主本体 Info.plist；插件自身 plist 亦声明同键。
- 与 ai-passport 仓库的独立 App（`voice-input-ble/mac/`）争抢同一 BLE 设备连接，不可同时启用；插件侧已做检测，独立 App 在场时拒启 BLE 并回执 `conflict=true`。
- 密码凭据只存本机登录钥匙串，不经过蓝牙、日志或剪贴板；设置页「验证钥匙串访问」为显式用户动作，设备触发路径永不弹窗。
