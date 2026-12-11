# 原生功能插件

MacTool 本体只运行插件平台、管理界面及菜单栏。没有默认业务插件，不会自行监听剪贴板、截屏或接管输入。原有功能分别是：

| 安装包 | 插件 ID | 内容 |
| --- | --- | --- |
| clipboard.mactool-plugin.zip | com.mactool.feature.clipboard | 历史、集合、快捷短语、搜索和粘贴 |
| screenshot.mactool-plugin.zip | com.mactool.feature.screenshot | 截图、编辑、OCR、翻译、长截图、钉图和上传 |
| launcher.mactool-plugin.zip | com.mactool.feature.launcher | 应用管理与快捷启动 |
| scroll.mactool-plugin.zip | com.mactool.feature.scroll | 鼠标、按键与滚动增强 |
| passvault.mactool-plugin.zip | com.mactool.feature.passvault | 密码库：条目管理、口令审批投放（剪贴板）、审计、多设备同步与远程批准；Rust 核心进程内链接，包内含 pwb 助手供 agent MCP 接入 |

## 安装与使用

1. 构建并启动新的 MacTool 宿主。
2. 准备需要的插件 ZIP；也可以使用完整的 `.mactool-plugin` 目录，不要只复制其中的 `.app`。
3. 点击菜单栏图标，进入「设置…」的「插件管理」页，选择插件 ZIP 或目录；也可直接拖入一个 ZIP 或目录。
4. 核对插件身份、完整性与能力声明。当前本地构建包使用临时代码签名，没有发布者签名或 Apple 公证，仅在信任来源时允许安装。
5. 打开启用开关，确认能力后插件自动启动。列表显示「运行中」；可直接点击「设置」。若启动失败，使用「重试启动」。技术信息、权限和卸载操作位于「更多」。
6. 按 macOS 提示给相应插件授权。剪贴板自动粘贴、启动器和输入增强可能需要辅助功能；截图需要屏幕录制；Finder 文件操作需要自动化授权。旧版宿主的权限不会自动转给新插件。

ZIP 安装以有界缓冲解码（压缩包不超过 256 MiB、单文件 128 MiB、总解压 1 GiB），先检查路径、文件类型、重复文件和 CRC，再验证完整性；不支持加密、符号链接或 ZIP64 压缩包。停用会停止该插件；卸载移除安装包、管理记录和贡献入口。全部卸载后恢复空宿主。插件随宿主退出，不是后台常驻服务。

## 构建

```sh
xcodegen generate
Scripts/build-native-plugins.sh --release
```

产物位于 `dist/native-plugins/`。脚本构建四个独立应用，校验 arm64 和 x86_64 二进制、生成 manifest 与双架构 integrity 清单、验证并打 ZIP。目标目录已有产物时会拒绝覆盖，请选择新的 `--output`。宿主仍使用 `build-and-run.sh` 构建。功能插件版本独立于宿主，目前为 2.0.0。

密码库插件用 `Scripts/build-passvault-plugin.sh --release` 单独构建：先在同级 `passvault` 仓库（`PASSVAULT_DIR` 可覆盖）构建 `pv-ffi` 静态库与 `pwb` 助手（arm64 + x86_64，固定 `MACOSX_DEPLOYMENT_TARGET=14.0`），再构建 Swift 插件并打成 `dist/passvault-plugin/passvault.mactool-plugin.zip`。插件数据位于 `MacTool-Data/plugins/com.mactool.feature.passvault/`；旧版独立保险库数据在首次激活时复制迁移（不移动源文件），DEK 钥匙串服务名与独立版相同。

## 代码与数据边界

- `MacTool/App`：宿主生命周期、安装管理、菜单与路由，不依赖业务库。
- `Plugins/NativeFeatures/Contracts`：构建和测试使用的清单元数据。
- `Plugins/NativeFeatures/Runtime`：四个插件复用的原生功能代码；不链接到宿主。每个生产进程只启动对应功能。
- `Plugins/NativeFeatures/Runner`：按各自应用 Info.plist 选择功能的进程入口。
- `MacToolNativeFeatureTests`：原有业务回归；独立测试宿主承载，不把业务链接回生产宿主。

插件包运行在独立进程，通过标准输入输出 RPC 接受激活、命令、停用和退出请求。原生窗口由插件持有。当前原生进程不是 macOS sandbox，能力清单和用户信任确认不能替代操作系统沙箱。

数据位于 `~/Library/Application Support/MacTool-Data/plugins/<pluginID>/`；偏好设置使用插件 bundle ID，凭据使用 `com.mactool.plugin.credentials.<bundleID>` 钥匙串服务。首次激活复制旧 `~/Library/Application Support/MacTool/` 中对应的数据库、启动器配置或上传历史，并迁移对应偏好设置和按需读取的旧凭据。SQLite 使用 backup API，保留源文件及 WAL 内容，不覆盖已存在的新数据。选择清除后写入禁止再次导入标记，保留旧目录也不会导致数据复活。

## 验证范围

真实进程集成测试覆盖四个包的安装、启用、激活、独立 PID、命令执行、停用后拒绝命令以及卸载。测试模式跳过真实事件监听、权限申请及用户数据迁移；迁移另用临时目录、独立偏好设置和 WAL 数据库验证。权限弹窗、真实截图、多显示器与鼠标交互仍需在交互桌面验收。

本轮具体测试数量与产物验证见 [验证记录](native-feature-verification.md)。
