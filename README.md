<p align="center">
  <img src="MacTool/App/Assets.xcassets/MacToolBrand.imageset/brand.png" width="88" alt="MacTool 图标">
</p>

# MacTool

MacTool 是一款 macOS 菜单栏效率工具，将剪贴板历史、鼠标与滚动增强、应用快捷启动、菜单栏整理和截图标注放进同一个应用，以统一的设置面板和权限中心管理。

**系统要求：macOS 14.0 或更高版本。** 提供 Apple Silicon 与 Intel 芯片通用的 Universal Binary。

[下载 Release](https://github.com/Martinsuper/MacTool/releases) · [构建记录](https://github.com/Martinsuper/MacTool/actions) · [反馈问题](https://github.com/Martinsuper/MacTool/issues)

## 功能

| 功能 | 说明 |
| --- | --- |
| 剪贴板 | 记录文本、图片和文件，支持搜索、预览、固定内容、集合与快捷短语 |
| 鼠标与滚动 | 平滑滚动、方向反转、速度与动画调整、修饰键操作、鼠标按键绑定 |
| 应用启动器 | 为应用分配全局快捷键，快速启动、切换到前台或隐藏应用 |
| 菜单栏整理 | 显示或收起菜单栏图标，支持自动隐藏与快捷键切换 |
| 截图 | 区域/窗口截图，标注、马赛克、序号与文字工具，钉图、OCR 取字、滚动长截图、美化与图床上传 |
| 统一设置 | 在概览中启停功能，集中管理系统权限与登录启动 |

各项功能可以独立关闭，关闭后保留已有配置。部分鼠标扩展按键的支持情况取决于设备型号和系统权限。

截图功能默认快捷键为 ⇧⌃⌥⌘S（可在设置的截图页修改；F1–F12 单键默认被系统用作媒体键，不建议使用）。确认截图用双击选区内部、编辑器 ✓ 按钮或 ⌘S；Esc 或右键取消。截图自动进入剪贴板历史。截图标注与钉图等模块改编自开源项目 [capcap](https://github.com/realskyrin/capcap)（MIT License, Copyright (c) 2026 realskyrin）。

## 安装与使用

1. 从 [Releases](https://github.com/Martinsuper/MacTool/releases) 下载对应版本的 DMG。
2. 打开 DMG，将 `MacTool.app` 拖入“应用程序”文件夹。
3. 从“应用程序”启动 MacTool。若提示无法验证开发者或无法检查恶意软件，在“系统设置 → 隐私与安全性”中找到 MacTool，点击“仍要打开”并确认。首次运行会显示概览页。
4. 按需开启功能，并在“权限与系统”中查看授权状态。

也可下载 ZIP，解压后将应用移入“应用程序”。详细步骤见 [安装说明](docs/INSTALL.txt)。发布版未经 Apple 公证，首次打开仍可能受系统拦截；若提示“已损坏”，请重新下载并核对同版本 SHA-256，仍失败时反馈完整提示和 macOS 版本。

MacTool 主要驻留在菜单栏，不显示常规 Dock 图标：

- **左键点击菜单栏图标**：打开剪贴板面板；剪贴板关闭时显示控制菜单。
- **右键点击菜单栏图标**：打开设置、退出等控制菜单。
- **再次从访达打开 MacTool**：显示设置窗口。

剪贴板、鼠标和启动器的快捷键可在各自设置页面中配置。设置采用紧凑布局，剪贴板、鼠标和启动器的细项通过页内分页切换。

## 权限说明

MacTool 不要求先授予全部权限。未授权时，可继续使用不依赖相关权限的功能。

| 权限 | 使用场景 | 授权位置 |
| --- | --- | --- |
| 辅助功能 | 自动粘贴、平滑滚动、鼠标按键操作、长截图自动滚动 | 系统设置 → 隐私与安全性 → 辅助功能 |
| 屏幕录制 | 截图与录屏画面捕捉 | 系统设置 → 隐私与安全性 → 屏幕录制 |
| 输入监控 | 部分鼠标设备的扩展输入 | 系统设置 → 隐私与安全性 → 输入监控 |
| 通知（可选） | 系统通知提示 | 系统设置 → 通知 → MacTool |

读取剪贴板历史、启动应用不需要辅助功能权限。输入监控按设备需要开启；普通剪贴板使用不需要此权限。通知仅在“权限与系统”中主动点击“开启通知”时请求。

授权后返回 MacTool，点击“重新检测权限”。鼠标设备仍不可用时，可尝试“重新连接设备”；部分系统权限变更可能需要退出并重新启动应用。

### 更新后授权不生效

请确认系统权限列表中的 MacTool 对应当前“应用程序”中的版本，而不是构建目录、DMG 或旧副本。必要时，在系统设置中移除旧条目，再添加当前应用。

当前 CI 发布流程使用 **ad-hoc 临时签名**，未接入 Developer ID 签名和公证。不同构建之间可能需要重新授权，也可能出现 macOS 安全提示。固定安装路径和有效、一致的签名有助于稳定应用身份，但不会替代用户的系统授权。

## 数据与隐私

剪贴板历史使用 SwiftData 存储在本机：

```text
~/Library/Application Support/MacTool/Clipboard.sqlite
```

在设置中可以调整保存类型、历史记录数量、排除规则和清理策略。快捷短语与剪贴板集合也保存在本地数据库中。

备份数据库前请退出 MacTool；如存在 `Clipboard.sqlite-wal`、`Clipboard.sqlite-shm`，应与数据库一起备份。数据库可能含有复制过的敏感内容，提交问题反馈时不要附上未经清理的历史数据。

## 从源码构建

### 开发环境

- 完整安装的 Xcode，包含 macOS SDK 与命令行工具。
- [XcodeGen](https://github.com/yonaskolb/XcodeGen)。
- 首次构建需要网络访问，以解析 Swift Package Manager 依赖。

使用 Homebrew 安装 XcodeGen：

```bash
brew install xcodegen
```

克隆并构建：

```bash
git clone https://github.com/Martinsuper/MacTool.git
cd MacTool
./build-and-run.sh
```

脚本会生成 Xcode 工程、构建 Debug 版本、校验签名、退出正在运行的 MacTool，将新版本安装至 `/Applications/MacTool.app`，并打开设置。已有应用会先备份，备份路径与构建日志路径会输出到终端。

**此脚本会替换本机已安装的应用。** 如只想编译而不安装，请使用下方的手动构建命令。

### 构建脚本配置

```bash
# 构建并安装 Release 配置
./build-and-run.sh Release

# 改用用户的 Applications 文件夹
MACTOOL_INSTALL_DIR="$HOME/Applications" ./build-and-run.sh

# 指定 XcodeGen 和构建缓存目录
XCODEGEN=/path/to/xcodegen \
MACTOOL_DERIVED_DATA=/path/to/DerivedData \
./build-and-run.sh

# 使用钥匙串中有效的固定签名证书
MACTOOL_SIGNING_IDENTITY="你的签名证书名称" \
MACTOOL_DEVELOPMENT_TEAM="你的 Team ID" \
./build-and-run.sh
```

默认使用 ad-hoc 签名，不会自动选择本机开发证书。指定证书时，如未设置 `MACTOOL_DEVELOPMENT_TEAM`，脚本会尝试从证书读取 Team ID。签名或构建失败时脚本会停止，不会继续安装旧产物。

### 手动构建与 Xcode 调试

`project.yml` 是工程配置源，`MacTool.xcodeproj` 由 XcodeGen 生成，不提交到仓库。

```bash
xcodegen generate --spec project.yml

xcodebuild \
  -project MacTool.xcodeproj \
  -scheme MacTool \
  -configuration Debug \
  -destination 'platform=macOS' \
  -derivedDataPath ./DerivedData \
  CODE_SIGN_STYLE=Manual \
  CODE_SIGN_IDENTITY="-" \
  build
```

也可以生成工程后执行 `open MacTool.xcodeproj`，在 Xcode 中选择 `MacTool` scheme 运行和调试。

## 测试

项目包含设置页面导航、统一权限中心、快捷短语管理等 UI 测试：

```bash
xcodegen generate --spec project.yml

xcodebuild \
  -project MacTool.xcodeproj \
  -scheme MacTool \
  -destination 'platform=macOS' \
  -derivedDataPath ./DerivedData \
  CODE_SIGN_STYLE=Manual \
  CODE_SIGN_IDENTITY="-" \
  test
```

UI 测试需要可交互的 macOS 桌面以及 Xcode 的自动化权限。若出现 `Timed out while enabling automation mode`，应先检查系统的自动化环境。测试模式使用内存中的剪贴板数据库，并默认跳过全局输入监听等启动副作用。

## 打包与发布

### 本地生成 DMG

`make-dmg.sh` 从 `DerivedDataRelease` 读取 Release 应用，因此打包时使用下面的构建路径：

```bash
xcodegen generate --spec project.yml

xcodebuild \
  -project MacTool.xcodeproj \
  -scheme MacTool \
  -configuration Release \
  -destination 'platform=macOS' \
  -derivedDataPath ./DerivedDataRelease \
  CODE_SIGN_STYLE=Manual \
  CODE_SIGN_IDENTITY="-" \
  clean build

./make-dmg.sh
```

产物位于仓库根目录：`MacTool-<版本号>.dmg`、`.zip` 和 `MacTool-<版本号>-SHA256SUMS.txt`。

打包脚本使用 `ditto` 创建暂存副本，清除副本的扩展属性，对所有 Mach-O 文件、嵌套 bundle 和主应用依次执行 ad-hoc 签名。签名后不再修改应用内容。DMG 挂载后和 ZIP 解压后均执行 `codesign --verify --deep --strict`，失败即停止发布。DMG 内包含安装说明。此流程验证完整性，不代表已通过 Gatekeeper 或 Apple 公证。

本地验收还需通过浏览器下载实际发布包，再安装并确认系统拦截提示和“仍要打开”流程；本机构建成功不能代替下载验收。CI 不把 ad-hoc 应用的 `spctl` 拒绝作为完整性校验失败。

### GitHub Actions

[Release 工作流](.github/workflows/release.yml) 支持两种触发方式：

- 推送 `v*` 标签：构建 Release、签名并校验 DMG / ZIP、上传构建产物，并创建 GitHub Release。
- 在 Actions 页面手动运行：构建并上传 DMG / ZIP、校验和与安装说明，不创建 GitHub Release。

发布前，先在 `project.yml` 中更新 `MARKETING_VERSION` 与 `CURRENT_PROJECT_VERSION`，提交需要发布的代码，然后推送匹配的版本标签。例如，准备发布 `1.0.3` 时：

```bash
git tag -a v1.0.3 -m "MacTool v1.0.3"
git push origin main v1.0.3
```

目前没有应用内自动更新源；可在“关于”页打开 GitHub Releases 下载新版。

## 项目结构

```text
MacTool/
├── App/                    # 应用生命周期、统一设置、图标与权限页面
├── Shared/                 # 权限状态、功能开关与共用 UI 组件
└── Features/
    ├── Clipboard/          # 剪贴板历史、集合、快捷短语
    ├── Scroll/             # 滚动引擎、鼠标按键与设备集成
    ├── Launcher/           # 应用列表与启动快捷键
    └── MenuBar/            # 菜单栏图标管理
MacToolUITests/              # UI 回归测试
Scripts/generate-app-icon.swift
project.yml                 # XcodeGen 工程定义
build-and-run.sh             # 本地构建、备份、安装与启动
make-dmg.sh                  # Release DMG 打包
.github/workflows/release.yml
```

重新生成应用图标：

```bash
swift Scripts/generate-app-icon.swift
```

图标资源会写入 `MacTool/App/Assets.xcassets`。

## 依赖与许可证

主要依赖包括 [Defaults](https://github.com/sindresorhus/Defaults)、[KeyboardShortcuts](https://github.com/sindresorhus/KeyboardShortcuts)、[LaunchAtLogin](https://github.com/sindresorhus/LaunchAtLogin-Modern)、[Settings](https://github.com/sindresorhus/Settings)、[Sauce](https://github.com/Clipy/Sauce) 和 [DGCharts](https://github.com/danielgindi/Charts)。完整依赖及版本要求见 `project.yml`。

仓库目前未提供根目录许可证文件。使用、修改或分发前，请核对项目与各上游组件的许可要求；不能将第三方依赖的许可证视为整个项目的许可证。

## 反馈问题

提交 [Issue](https://github.com/Martinsuper/MacTool/issues) 时，请尽量附上 macOS 版本、MacTool 版本、复现步骤和相关权限状态；鼠标问题还请注明设备型号。截图与日志请先移除剪贴板内容等私人信息。
