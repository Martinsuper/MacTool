# MacTool

MacTool 是一款 macOS 菜单栏效率工具，提供剪贴板历史、鼠标与滚动增强、应用启动器和截图。应用使用 macOS 系统框架，构建时无需下载 SwiftPM 运行时依赖。

项目的模块关系、运行流程、存储与并发设计见 [架构设计文档](docs/architecture.md)。

支持 macOS 14 及更新版本。分发包同时包含 Apple Silicon 和 Intel 架构。Apple 翻译需要 macOS 15 或更新版本。

## 功能

| 功能 | 用法 |
| --- | --- |
| 剪贴板 | 左键点击 MacTool 图标或按 ⇧⌘C 打开最近历史，悬停记录可查看文字或图片预览，单击记录或快捷短语即可复制。完整历史支持 SQLite FTS5 中英文搜索、类型与集合筛选、固定、快捷短语，以及批量/按序粘贴和手动导入导出。 |
| 鼠标与滚动 | 支持平滑、方向反转、按应用覆盖和按键绑定。标准鼠标按键由 macOS 输入事件识别。特定设备独有的按键能否录制取决于设备向 macOS 提供的事件。 |
| 应用启动器 | 添加应用后设置全局快捷键。同一应用位于前台时，再按快捷键可将其隐藏。 |
| 截图 | 按 ⇧⌃⌥⌘S 开始截图。拖动截取区域，点击截取窗口，按 Esc 退出。编辑器支持画笔、箭头、序号、马赛克与模糊标注（均可撤销 / 重做）、裁剪、美化、OCR、二维码、钉图、长截图和上传。Finder 批量钉图显示处理进度，支持取消并保留已打开的图片。大图使用后台生成的显示预览，导出保留原始分辨率、色彩与位深。OCR 结果可直接复制、翻译回写或在搜索网站中打开；上传时显示进度，并在上传历史中保留最近的链接。 |

右键点击 MacTool 图标可打开功能菜单和设置。各功能可单独启停，设置会保留。

右键菜单顶部保留最近剪贴板和开始截图，并显示当前配置的快捷键。独立截图编辑器、剪贴板图片编辑、取色和 Finder 文件操作归入「图片与文件工具」；应用启动器通过子菜单启动或管理应用。所有功能配置统一从「设置…」进入。

## 安装与升级

当前默认发布免证书版（文件名带 `ad-hoc`），使用临时签名，未经过 Apple 公证。从发布页下载 DMG，将 MacTool 拖到“应用程序”。首次打开若被 macOS 拦截，在确认下载来源后进入“系统设置 → 隐私与安全性 → 仍要打开”。无需关闭系统安全检查；受管理的 Mac 可能不允许此操作。[免证书版安装说明](docs/INSTALL-AD-HOC.txt) · [Apple 官方说明](https://support.apple.com/zh-cn/102445)。升级前请退出旧版，再覆盖应用。对从早期临时签名迁移到正式签名的安装，macOS 可能要求重新授权。可在“权限与系统”查看权限状态。[发布页](https://github.com/Martinsuper/MacTool/releases) · [安装说明](docs/INSTALL.txt)

- 辅助功能用于自动粘贴、鼠标增强和模拟滚动。
- 屏幕录制用于截图与长截图。
- 自动化用于读取 Finder 当前选中的文件。首次执行 Finder 钉图或上传时按 macOS 提示授权。
- 登录启动通过 macOS 登录项管理。

## 数据和服务

剪贴板数据库位于 ~/Library/Application Support/MacTool/ClipboardLibrary.sqlite。升级时，应用会用 SQLite 快照导入旧库中的历史、固定项、集合和快捷短语。旧库和其快照会保留，快照位于同目录下的 Clipboard Backups。备份或移动当前数据库前请先退出应用。

系统标记为机密或临时的剪贴板内容会被跳过。可在设置中暂停记录、排除应用或内容、限制历史大小并清理历史。剪贴板不再定时备份，历史作为本地临时数据保留；设置页的「导入导出」仍可手动导出历史、固定项、集合和快捷短语。升级迁移或隔离不兼容数据库时仍保留原库快照，已有备份不会自动删除。性能基准见 [剪贴板性能](docs/clipboard-performance.md)。

默认 OCR 使用本机 Apple Vision。选择云端 OCR 后，识别会发送选中的截图；选择网络翻译时会发送待翻译文本；上传时将文件发给你选择的存储服务。OCR、翻译和上传的密钥存放在登录钥匙串。旧配置会在读取时迁移，钥匙串写入成功后清理原偏好设置中的密钥。

上传历史保存在 ~/Library/Application Support/MacTool/upload-history.json，最多保留 200 条成功上传的链接；文件权限为仅当前用户可读写，损坏时会备份为 upload-history.corrupt-*.json 并重新开始记录。

## 从源码构建与验证

需要 Xcode 和 XcodeGen。

### 一键构建并安装到本机

```bash
./build-and-run.sh              # Debug 构建 → 安装到 /Applications → 启动
./build-and-run.sh --release    # Release 构建后同样安装并启动
./build-and-run.sh --test       # 先跑 MacToolCoreTests，再安装启动
./build-and-run.sh --clean      # 清空 DerivedData 后重建
./build-and-run.sh --no-launch  # 只构建安装，不启动
MACTOOL_INSTALL_DIR=~/Applications ./build-and-run.sh   # 装到用户目录，无需写 /Applications
```

脚本会自动生成工程、编译、校验签名、备份旧版本并替换安装；缺少 XcodeGen 时会尝试用 Homebrew 安装。默认使用临时签名，设置 `MACTOOL_SIGNING_IDENTITY`（可选 `MACTOOL_DEVELOPMENT_TEAM`）可改用正式证书，便于系统稳定保留已授予的权限。

### 手动步骤

```bash
brew install xcodegen
xcodegen generate --spec project.yml
swiftlint lint --strict
swiftformat --lint .
xcodebuild -project MacTool.xcodeproj -scheme MacTool -destination 'platform=macOS' \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- -only-testing:MacToolCoreTests test
```

静态检查使用 `.swiftlint.yml` 与 `.swiftformat` 中的宽松基线（只启用存量代码已满足的规则，豁免项在文件内注明原因）。CI 固定使用 SwiftLint 0.65.1 与 SwiftFormat 0.64.7，本地请保持同版本或在改动规则前先跑通这两条命令。

完整 UI 测试需要可交互的 macOS 桌面和 Xcode 自动化权限。运行上面的命令时移除 `-only-testing:MacToolCoreTests` 即可包含 UI 测试。测试使用独立的临时数据或内存数据库。

## 插件开发

插件开发者入口见 [插件开发者指南](docs/plugin-developer-guide.md)，版本、契约与退出码对照见 [兼容矩阵](docs/compatibility-matrix.md)。声明式示例包位于 `docs/examples/`，可直接用工具的 `validate` 命令校验。

## 打包与发布

`./make-dmg.sh --ad-hoc` 生成免证书版 DMG、ZIP 和 SHA-256 清单，文件名明确带 `ad-hoc`，包内附首次打开说明。无需 Developer ID 或公证密钥。标签发布默认使用此路径，测试核心功能、构建 Apple Silicon / Intel 通用二进制并验证临时签名后创建 GitHub Release 草稿；预发布标签自动标记为 prerelease。

`./make-dmg.sh` 保留原有本地开发打包行为。若以后需要 Apple 公证，可用 `./make-dmg.sh --production`，或在版本标签上手动触发发布工作流并选择 `signing_mode=developer-id`；该可选路径需要 **Developer ID Application** 签名和 Apple 公证凭据。

打包前会校验 `project.yml` 的 `MARKETING_VERSION` 与当前 `git tag` 一致（支持 semver 预发布段，如 `v1.1.0-beta.1` 对应 `1.1.0-beta.1`）；`--production` 还要求 HEAD 位于对应 tag 上。只想跑预检、不实际打包时使用 `./make-dmg.sh --dry-run`（正式发布为 `--production --dry-run`）。Release 配置启用 Hardened Runtime（Debug 保持关闭），`Scripts/sign-release.sh` 会复核签名带 `runtime` 标记，缺失时直接失败。

只有可选的 Developer ID 发布路径需要在 GitHub 的 `production` 环境配置以下 secrets。可用 `./Scripts/release-readiness.sh` 只读检查密钥名称。免证书版不需要这些配置。发布检查清单、已知限制与最终任务索引见 [发布就绪报告](docs/release-readiness.md)。

- `MACTOOL_CERTIFICATE_B64` 和 `MACTOOL_CERTIFICATE_PASSWORD` 对应 Developer ID Application 的 PKCS#12 文件及密码。
- `MACTOOL_NOTARY_KEY_B64`、`MACTOOL_NOTARY_KEY_ID` 和 `MACTOOL_NOTARY_ISSUER` 对应 App Store Connect 公证 API 密钥。

本地公证可设置 `MACTOOL_SIGNING_IDENTITY` 和 `MACTOOL_NOTARY_PROFILE`，后者是事先存入钥匙串的 notarytool 配置名。打包前先用 Release 配置构建 `arm64 x86_64` 通用版。标签必须与包内版本一致。

草稿发布前，用干净账户从浏览器下载安装，并验收旧版覆盖升级。至少检查以下路径。

- Apple Silicon 和 Intel 上正常启动，覆盖 macOS 14 与当前支持的系统版本。
- 检查未授权、拒绝、授权及权限撤回时的滚动、粘贴、截图和 Finder 操作。
- 确认覆盖安装后快捷键、历史、固定项、集合、快捷短语及已配置的服务仍可访问。
- 在多显示器和高分辨率屏幕验证截图、标注、保存、长截图和钉图。使用测试凭据逐一验证准备公开支持的云服务。

反馈问题时请附上 MacTool 版本、macOS 版本及复现步骤；可在「设置 → 关于 → 复制诊断信息」一键复制这些内容（含权限状态和剪贴板数据库大小，不含剪贴板内容）。鼠标问题请注明设备型号。[问题反馈](https://github.com/Martinsuper/MacTool/issues)

本轮收尾的实现、验证结果与平台限制见 [后续任务完成记录](docs/followup-completion.md)。
