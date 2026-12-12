# PassVault 插件安装与使用指南（Agent 版）

> 本文档写给执行安装/配置/排障的 AI agent。用户只需在少数几步到场：
> 解锁保险库（Touch ID）、批准口令投递、核对设备指纹。凡标注「须用户操作」的步骤，agent 不要代替、不要绕过。
> 插件 ID：`com.mactool.feature.passvault`；当前版本以 `PassVaultCatalog.version` 与 GitHub release `passvault-v<version>` 为准（写本文时为 1.0.8）。

## 1. 架构速览（先理解再动手）

- 插件是独立 `.app` 进程（`MacToolPassVaultPlugin`），进程内经 C ABI（`Bridge/pv_ffi.h` → `libpv_ffi.a`）链接 Rust 核心 `pv-service`。**插件进程就是保险库的唯一持库进程**，同时在 Unix socket 上兼任 `pwbd` 守护进程，服务于包内 `pwb` 助手（MCP stdio server 与 CLI 都经此 socket 转发）。包内 `Resources/pwb` 自内部合并版起是 tiny 启动器：置 `MACTOOL_PASSVAULT_PWB_MODE=1` 后 exec 插件主二进制的 pwb 模式（Rust 核心全包仅链一份），路径与 argv 行为不变，agent 无感知。
- 因此不存在"另外再起一个 daemon"这回事：MCP/CLI 可用的前提是 **MacTool 在运行、插件已激活、保险库已解锁**。
- 数据目录（插件私有）：`~/Library/Application Support/MacTool-Data/plugins/com.mactool.feature.passvault/`，含 `vault.db`、`sync.json`（含 S3 密钥，0600，绝不进 git/日志）、`policy.json`、`approve.json`。
- 旧版独立 PassVault 应用的数据在 `~/Library/Application Support/passvault/`。插件首次激活时单向复制（不移动、不覆盖）`vault.db` 等文件到插件目录。插件目录的库是安装插件后的权威库；不要再让新配置指向旧目录的库。
- Socket 路径规则：插件优先用数据目录下的 `pwbd.sock`，但 macOS `sun_path` 上限 104 字节，完整路径超 100 字节时回退旧目录 `~/Library/Application Support/passvault/pwbd.sock`（通常就是这个）。**实际路径以插件「设置」页显示为准，不要自己猜**；agent 配置前用 `lsof -U | grep pwbd` 核实监听者是 `MacToolPassVaultPlugin`。
- 安装落地位置：`~/Library/Application Support/MacTool-Data/packages/com.mactool.feature.passvault/<version>/`；版本记录在同目录上层的 `plugin-management.json`（字段 `activeVersion` 决定宿主加载哪一版）。

## 2. 方式 A：从 GitHub 下载安装（推荐，普通用户/agent 日常升级）

1. 打开 release 页：`https://github.com/Martinsuper/MacTool/releases/tag/passvault-v<version>`，下载附件 `passvault.mactool-plugin.zip` 与 `PassVaultPlugin-<version>-SHA256SUMS.txt`。
2. 校验：`shasum -a 256 passvault.mactool-plugin.zip` 与 SUMS 文件中的哈希一致后解压，得到 `passvault.mactool-plugin/` 目录（内含 `MacToolPassVaultPlugin.app`、`manifest.json`、`integrity.json`）。
3. 在 MacTool 中安装/更新：在插件管理页对新包执行更新（或卸载旧版后重装，数据保留在插件数据目录不受影响）。manifest 声明的能力：`vault.read`、`vault.write`、`secret.resolve`、`clipboard.write`、`network.egress`，安装时按宿主提示确认。
4. 打开密码库窗口确认版本与状态（头部显示锁定状态；设置页可见三条路径）。

注意：zip 在 release 中是传输形态；宿主实际加载的是解压后的 `.mactool-plugin` 目录内容。若插件管理页无法直接选 zip，先解压再在管理页选择目录。

## 3. 方式 B：手动落地安装包（宿主 UI 不可用时的备用路径）

仅当 UI 安装走不通时使用，全程宿主必须先退出：

1. 退出 MacTool（AppleEvent quit 优雅退出，不要 kill -9）。
2. 备份 `plugin-management.json` 到 `~/Library/Application Support/MacTool Backups/` 下带时间戳的目录。
3. 把解压后的包内容复制到 `.../MacTool-Data/packages/com.mactool.feature.passvault/<version>/`（目录内应有 `.app`、`manifest.json`、`integrity.json` 三项）。
4. 用 MacToolPluginTool 对该目录验包，必须输出 `verify: ok`（工具随构建脚本产物生成，默认在 `build/PassVaultPlugin/Build/Products/Release/MacToolPluginTool.app/Contents/MacOS/MacToolPluginTool`）：
   `MacToolPluginTool verify <目录>`。
5. 修改 `plugin-management.json` 中该插件记录的 `activeVersion` 为新版本（其余字段含 `enabledIntent`、`grantedCapabilities` 原样保留；不要删记录、不要改 pluginID）。JSON 重写后确保仍可被 `python3 -m json.tool` 解析。
6. 重新启动 MacTool，确认记录仍为新版本且插件子进程出现：`ps aux | grep MacToolPassVaultPlugin`（路径应指向新版本 packages 目录）。子进程也可能在首次打开密码库时才拉起，未出现先打开一次窗口再判断。

## 4. 方式 C：从源码构建（开发/改 Rust 核心时）

前置：同级目录有 `passvault` 仓库（或用 `PASSVAULT_DIR` 指向）；rustup stable 工具链及 `aarch64-apple-darwin`、`x86_64-apple-darwin` 两个 target（脚本在检测到 rustup 时自动补齐）；Xcode 与 xcodegen。

```bash
Scripts/build-passvault-plugin.sh --output "$PWD/dist/passvault-plugin-<version>"
```

- `--output` 目录必须不存在，脚本拒绝覆盖已有产物；默认输出为 `dist/passvault-plugin/`。
- 脚本在 passvault 仓库执行 `cargo build -p pv-ffi -p pv-pwb --features pv-pwb/sync-s3`（双架构、release、`MACOSX_DEPLOYMENT_TARGET=14.0`），lipo 后把 `libpv_ffi.a` 与 `pwb` 放入 `Plugins/PassVault/Lib/`，再构建 Swift 插件并用 MacToolPluginTool `validate/package/verify` 打包。
- **sync-s3 不能漏**：漏带 feature 时 S3 中继在配置期直接报 `relay error: this build has no object-storage support`。脚本已加构建期护栏（产物必须含 opendal 痕迹），护栏失败即中止，不要绕过它继续出包。
- 版本号有两处必须同步：`Plugins/PassVault/Contracts/PassVaultCatalog.swift` 的 `version` 与 `project.yml` 中 PassVault 目标的 `MARKETING_VERSION`。改版发版遵循现有惯例：提交 bump → 推 `main` → lightweight tag `passvault-v<version>` → `gh release create` 附 zip 与 SHA256SUMS。
- 构建产物验包：`MacToolPluginTool verify <输出>/passvault.mactool-plugin` 须 `ok`。

## 5. 首次使用：建库或入网（须用户在场）

打开密码库窗口（宿主菜单/插件管理页入口），未建库时显示引导页，二选一：

- **创建新保险库**：生成 DEK 存入系统钥匙串；随后在插件内管理条目，并可去「同步」页启用同步（须 Touch ID 确认）：中继二选一——`fs` 文件夹（iCloud Drive/Syncthing 文件夹等，零对象存储依赖）或 `S3` 对象存储（endpoint/region/bucket/prefix/access key/secret key，七牛 Kodo、R2、MinIO、OSS 等 S3 兼容端点均可）。
- **使用配对码加入已有同步网格**：在原设备生成配对码（原设备「同步」区/`pwb sync code`），整段粘贴（保留 `PVSYNC1.` 前缀与全部字符；字段是明文等宽框，粘贴后请核对完整性），填写本机设备名点「加入同步网格」。代码携带 DEK 时为直接加入（无审批）；旧码为「发请求 → 原设备核对指纹授权 → 本机拉取快照」流程，指纹核对必须由用户完成。
- **配对码按口令对待**：它是 bearer credential（base64 明文 JSON，含保险库 DEK 与 S3 secret key）。不得回显进聊天/日志、不得提交进任何仓库、不得用截图外传；泄漏后在原设备重新生成配对码并轮换中继密钥（`sync_relay_update`），旧码作废。
- 旧版独立应用已建库的用户：无需重新建库，首次激活自动迁移复制。引导页本应不出现；若出现，说明插件数据目录里没有 `vault.db`，先确认迁移源（旧目录）是否还在，不要盲目新建库覆盖网格身份。

## 6. MCP 配置（agent 接入保险库的正道）

### 6.1 前置条件

- MacTool 运行中、密码库插件已激活且**已解锁**（锁定状态下 MCP 调用会被守护进程拒绝）。
- 配置里的三个路径全部用插件「设置」页的现成值（可点「复制配置」一次性拷走 JSON），不要手拼：
  - `command`：用**稳定路径**（设置页「复制配置」现成的即是）：`.../packages/com.mactool.feature.passvault/current/MacToolPassVaultPlugin.app/Contents/Resources/pwb`——宿主在启动扫描与每次激活前把 `current` 软链对齐到当前活动版本（相对目标、原子替换），插件升级后路径不变。不要把带版本号的包内路径（`.../<version>/...`）写进配置——那是旧做法，升级后路径即失效。
  - `--vault`：插件数据目录的 `vault.db` 绝对路径。
  - `--socket`：设置页显示的实际 socket 路径（本机即回退短路径，见 §1）。

### 6.2 Claude Code

```bash
# 旧条目若指向失效路径（如不存在的卷路径），先按提示 remove 再 add
claude mcp remove passvault -s user
claude mcp add passvault -- <pwb绝对路径> \
  --vault <插件vault.db绝对路径> \
  --socket <实际pwbd.sock绝对路径> mcp
claude mcp get passvault   # 核对 Command/Args；随后重启 Claude Code 会话使之生效
```

等价的通用 JSON（Claude Desktop `claude_desktop_config.json`、Cursor、其它吃 `mcpServers` 的客户端通用）：

```json
{
  "mcpServers": {
    "passvault": {
      "command": "<pwb绝对路径>",
      "args": ["--vault", "<插件vault.db绝对路径>", "--socket", "<实际pwbd.sock绝对路径>", "mcp"]
    }
  }
}
```

### 6.3 OpenCode

在 `~/.config/opencode/opencode.json` 的 `mcp` 段写（注意 OpenCode 是 `command` 数组而非 `command`+`args` 分离）：

```json
{
  "mcp": {
    "passvault": {
      "type": "local",
      "enabled": true,
      "command": ["<pwb绝对路径>", "--vault", "<插件vault.db绝对路径>", "--socket", "<实际pwbd.sock绝对路径>", "mcp"]
    }
  }
}
```

改完重启 OpenCode 会话（运行中的会话不会热加载新 MCP 配置）。

### 6.4 工具面（已实测，以服务端 `tools/list` 为准）

服务器名 `passvault`，共四个工具：

| 工具 | 参数 | 语义与红线 |
|---|---|---|
| `search_items` | `query`、`limit`（默认 20，上限 100） | 只返回条目标题/URL/用户名/标签及引用 `pv://<标题>#<字段>`，**永不返回口令明文**。查不到先扩大 query 或放宽 limit，不要猜引用。 |
| `resolve` | `ref`、`destination`（`clipboard` 默认 / `file`）、`ttl`（默认 15 秒）、`approval`（省略跟随策略 / `popup` / `headless`） | 唯一取口令路径：把口令送进系统剪贴板（自动清除）或 0600 临时文件，agent 只收到回执、看不到明文。批准路由跟随 `policy.json`：本机 mcp 调用方为 approve + 300 秒缓存（先弹应用内横幅一键批准、缓存窗口内同作用域免弹），显式 `approval="popup"` 可强制弹窗、`"headless"` 强制终端口令确认；解锁/密钥分发才走 Touch ID 强认证。`file` 模式下 agent **绝不读取该文件、不复述内容**——用户自己在终端 `cat`。headless 时返回 pending id，让用户 `pwb approve <id>` 或在插件横幅输确认口令批准后再调一次。 |
| `add_item` | `title`（必填）、`url`、`username`、`notes`、`tags`、`password`、`fields[]` | 存新条目。标题唯一且大小写不敏感、不可覆盖，**写入前先 `search_items` 防重复**；口令值只能用用户在本轮对话中亲口给的，**禁止编造**；结果只有 `{id, title}`，写入记审计。 |
| `update_item` | `ref`（必填）、`notes`、`url`、`username`、`tags` | 维护**已有**条目的非秘密元数据。用 search 返回的 `ref` 定位（`#` 后字段段忽略）。Patch 语义：省略不改、空串清空、tags 传则整表替换（`[]` 清空）；至少传一个。**改不了标题和任何口令字段**——要换口令仍走 UI 设值，不要把秘密写进 notes。结果只有 `{id, title}`，审计记调用方与变更字段名（不记值）。改备注前若需保留原文，先向用户确认（search 不返回现有 notes）。 |

### 6.4.1 备注（notes）格式约定：Markdown

备注是 **Markdown 文本**，密码库 UI 的「备注」页签会渲染成结构版式（点页签右端「编辑备注」就地编辑 Markdown 源码，长备注可「展开编辑」用源码/预览分栏大编辑器；「编辑元数据」弹窗只维护标题/URL/用户名/标签）。agent 经 MCP 写入 `notes` 时必须遵循：

- **支持子集**（与 UI 渲染器一致）：`##` 标题（条目标题已是页题，正文分节用 `##`）、段落、**粗体** / *斜体* / ~~删除线~~、`行内代码`、`[链接](url)` 与裸 http(s) 链接、`-` / `1.` / `- [ ]` 列表（缩进嵌套）、`>` 引用、三反引号围栏代码块、`---` 分割线、简单表格。图片只显示替代文本（不加载网络图片）、原始 HTML 按字面显示，不要依赖它们。
- **写法惯例**：IP / 主机名 / 路径 / 命令 / 端口 / 配置键用行内代码；映射关系用表格；多行配置与命令示例用围栏代码块；引用其他条目用代码形式的 `pv://<id>`（如 `` `pv://17` ``）；来源出处可写在首行。
- **事实保真**：整理或润色只改结构与措辞，IP、路径、命令、日期、端口、公钥等事实必须逐字保留，不得杜撰或删减。
- **读取限制**：`search_items` 不返回现有备注，`update_item` 写备注是**整段覆盖**——重写前必须先经用户同意从 UI 或本地 `pwb show` 取得原文，整理成对照稿经用户确认后再写，写后回读核对。
- **红线**：notes 永不写任何秘密值（口令、token、私钥、订阅密钥）；只记录架构、位置与维护信息。

### 6.5 连通性自检（agent 可独立执行，全程不碰明文）

1. `lsof -U | grep pwbd` 应显示 `MacToolPassVaultPlugin` 在监听预期 socket。
2. 对 pwb 发 MCP 握手 + `tools/list`，应见 `add_item/resolve/search_items/update_item` 四个工具（stdio：依次喂 `initialize`、`notifications/initialized`、`tools/list` 三行 JSON-RPC）。旧版插件包只有前三个，缺 `update_item` 说明该升级插件（见 §2）。
3. 调一次 `search_items`（空 query、小 limit）只核对返回了引用数组即算通，不需要读任何口令；返回 daemon unavailable 即回到 §7 排查前置条件。

注意：MCP 模式下服务端以插件进程持有的库为准；`--vault` 参数按设置页原样带上（与 CLI 共用同一份启动参数，避免路径分叉）。曾经用开发机自编 `pwb`（不带 `--vault/--socket`）的旧配置不要沿用：它默认连旧版独立应用的库/路径，与插件库会分叉。

## 7. 排障速查

| 现象 | 判因与处置 |
|---|---|
| `relay error: this build has no object-storage support` | 插件构建漏了 `sync-s3` feature（≤1.0.3 或自编包）。升级到 ≥1.0.4 的正式 release，或用当前 `Scripts/build-passvault-plugin.sh` 重编（脚本有护栏拦截）。 |
| `s3 blocking init failed: ... failed to get current handle` | 1.0.4 的 FFI 无运行时 bug。升级 1.0.5（含上游 pv-sync 运行时进入修复）。 |
| 配对码加入/S3 同步在网络层超时或连接失败 | 看报错里的 URL 是否为码内 endpoint；S3 客户端内置 10s 连接 / 60s 操作超时。核对 endpoint/region/bucket/密钥对、桶策略与配对码是否同一套（码里自带中继配置，不要在加入页改中继）。 |
| MCP 报 daemon 不可用 / 连接被拒 | MacTool 未运行、插件未激活、保险库锁定、socket 路径不对，四选一排查：`ps` 看插件子进程、`lsof -U \| grep pwbd` 看监听路径、打开密码库窗口确认已解锁、配置里的 socket 改用设置页现值。 |
| Claude Code 里 passvault 显示已连接但工具调用失败 / 路径不存在 | 旧条目指向已失效的 pwb 路径（如旧卷挂载路径）。按 §6.2 remove 后重新 add，并 `claude mcp get passvault` 核对。 |
| 插件子进程没拉起 | 先打开一次密码库窗口触发激活；再核对 `packages/<id>/` 下有记录版本对应目录、`plugin-management.json` 的 `activeVersion` 与目录一致；用 §3 的验包命令确认包完整。 |
| 打开插件提示无法打开保险库 | 多为钥匙串条目与当前二进制签名不匹配（换包签名后常见）或旧库迁移中途缺文件，在插件窗口按提示完成钥匙串授权；仍失败时保留原始错误原文交给维护者，不要删 `vault.db` 反复重试。 |
| 配对码粘贴不进去 | 1.0.3 已修（主菜单 + 明文等宽字段），升级后以合成按键验收；不要用 SecureField 形态的旧包。 |
| 改了 MCP 配置不生效 | 客户端多数只在启动时加载 MCP：重启 Claude Code / OpenCode 会话；再用 §6.5 的握手测试与客户端配置核对排除路径问题。 |

## 8. Agent 操作红线（任何情况下不得违反）

1. 不得要求用户把口令明文发在聊天里；收到的口令只经 `resolve`（剪贴板/文件）使用或经 `add_item` 入库，模型侧不复述、不写日志、不进任何文件。
2. 不得读取 `resolve` 的 file 模式临时文件；不得打印 `sync.json`、配对码、DEK 文件内容。
3. 删除条目、停用同步、轮换中继、`destroy` 等破坏性操作必须先向用户确认；`add_item` 写入前先检索防重。
4. 不得把 `vault.db`、`sync.json`、配对码提交进 git 或粘贴进 issue/release；发版附件只允许插件 zip 与校验文件。
5. 升级插件后必须同步更新 MCP 配置里的 pwb 路径（版本目录会变）；长期方案是用 §6.1 的稳定软链再升级时刷新软链。
