# MacTool 插件开发者指南

> 从新建到打包交付的完整路径。本文所有命令、版本与退出码均以当前代码为准；逐项数值出处见 [兼容矩阵](compatibility-matrix.md)。随附可直接校验的声明式示例包位于 `docs/examples/`。

## 1 范围与诚实边界

工具名为 `mactool-plugin`，职责是创建模板、校验清单、打包、核验包、运行合规测试与开发重载。以下能力当前为「待接入」，工具不会冒充已完成，阅读时请先确认：

| 能力面 | 当前口径 | 状态 |
| --- | --- | --- |
| 发布签名生成 | 默认签名闭包恒返回未签名，`package` 写出的 `integrity.json` 不含发布者签名 | 待接入（签名闭包由装配方注入，CLI 无签名参数） |
| 发布签名验证 | 签名存在时走发布模式，但默认验证器恒拒绝（诊断「未配置签名验证器」） | 待接入（验证器由装配方注入） |
| 真实服务账户 | 合规测试与目录夹具只用假端点、假账户与夹具场景，不访问真实账户 | 待接入（真实账户验收不在工具内） |
| 原生插件重建装配 | `dev` 的 CLI 默认原生重建器恒拒绝（`unconfigured`）；真实宿主重建需宿主侧装配后注入 | 待接入 |
| 统一二进制分发 | 工具由本仓库的 `MacToolPluginTool` 目标构建，未见随仓分发的预编译二进制 | 按第 2 节自行构建 |

其余路径——`new`、`validate`、`package`（未签名口径）、开发模式 `verify`、`test`、`dev`（`process` 与声明式形态）——以代码实际行为为准。

## 2 工具来源与约定

工具源码在 `MacToolPluginTool/`，由 `project.yml` 中的 `MacToolPluginTool` 目标与 `MacToolPluginTool` scheme 构建，入口为纯命令行薄封装，不导入 AppKit 或 SwiftUI。构建产物即插件工具可执行文件；本文以 `mactool-plugin` 指代它（例如自行设置别名或加入 `PATH`），目录参数一律用相对路径占位符，替换为你自己的插件目录即可直接执行。

```bash
mactool-plugin --help
```

帮助文本（`--help`、`help` 或 `-h`，退出 `0`）如下，要点是子命令面以此为准，而不是上位设计文档中的早期示例写法：

```text
用法：mactool-plugin <子命令> ...
  validate <dir>                            校验插件清单与执行入口
  package <srcDir> <outDir> [--arch <a>]    校验并打包（输出目录须不存在或为空）
  verify <dir>                              按完整性清单核验包
  new <outDir> --template swift|declarative 生成模板（输出目录须不存在或为空）
  dev <dir>                                 开发调试会话（监听变更重载，SIGINT/SIGTERM 停会话退出）
  test [--mode native|external|all]         合规测试（缺省 all；原生与外部同语义）
  --help | help                             显示本帮助
```

注意三处与早期设计示例的差异，均以当前解析器为准：`package` 是单架构参数 `--arch`（不是复数形式）；`test` 不接受目录参数（不写 `test .`，也不接受套件参数）；`dev` 不接受 profile 参数（只接受一个目录）。

## 3 新建插件：`new`

```bash
mactool-plugin new ./my-swift-plugin --template swift
mactool-plugin new ./my-declarative-plugin --template declarative
```

两种写法都支持：`--template <值>` 与 `--template=<值>`。输出目录必须不存在或为空目录；已存在且非空会被拒绝（退出 `1`，类别 `destinationNotEmpty`），不会覆盖。

成功时标准输出一行摘要：`new: ok template=<swift|declarative> files=<相对路径逗号列表（排序）>`。

### 3.1 Swift 模板文件清单

| 文件 | 用途 |
| --- | --- |
| `manifest.json` | 声明 `inProcess` 执行：模块名 `ExamplePluginModule`、入口符号 `mactool_example_entry`，命令 `com.example.swift-template.run`（标题「运行示例」），平台 `macos`、最低版本 `14.0`，激活事件 `onCommand:com.example.swift-template.run` |
| `plugin.lock` | 版本锁定记录（四行字段来源见第 10 节） |
| `README.md` | 模板说明（校验、打包、核验的操作提示） |
| `Sources/ExamplePlugin.swift` | 最小入口桩：`ExamplePluginModule` 枚举两常量与 `mactool_example_entry()` 函数，只返回模块名 |

诚实边界：该模板只是入口桩，不含业务 `PluginModule`、`CommandHandler` 或服务实现。`manifest.json` 的 `execution.module` 与 `execution.entrySymbol` 必须与源码中的模块名和入口符号逐字一致；真实原生插件还需按 SDK 实现并与宿主共同构建，不能只改桩文件就视为可运行插件。

### 3.2 声明式模板文件清单

| 文件 | 用途 |
| --- | --- |
| `manifest.json` | 声明 `declarative` 执行，`workflowPath` 为 `workflows/main.json`；贡献含工作流路径与两个命令 `com.example.declarative-template.prepare`（「准备文本」）、`com.example.declarative-template.render`（「渲染结果」） |
| `plugin.lock` | 版本锁定记录（四行字段来源见第 10 节） |
| `README.md` | 模板说明（校验、打包、核验的操作提示） |
| `workflows/main.json` | 工作流定义：节点 `fetch` 调用 `prepare` 命令（错误策略 `continue`、超时 `10000` 毫秒），节点 `render` 调用 `render` 命令、依赖 `fetch`，参数以 `${node.fetch.output}` 引用上游输出 |

模板中的命令只是声明示例；工作流节点要真正执行，须有对应的命令实现可供宿主统一路由调用。只做过 `validate` 只能证明声明一致，不能证明命令已有实现。

### 3.3 关于 `plugin.lock` 是否必需

模板总是随附生成 `plugin.lock`，但当前工具只生成它、不解析它：`validate` 与 `package` 都不要求该文件存在，也不校验其内容；`package` 若在源目录中看到它，会像其他普通文件一样登记进完整性清单。因此删除它 `validate` 仍可通过，只是打包清单少一项。本指南随附示例保留了该文件，以保持与模板生成口径一致；你也可以从中删去后自行打包，行为差异仅在清单文件数。

### 3.4 MCP 模式接入

生成模板只是入口桩，不含下述 MCP 分支。若 Swift 进程插件还要以标准 MCP stdio 对外暴露工具，在自己的 `main` 里按启动参数分流即可；模式参数名由插件入口自行约定，下例沿用 Mark Review 的 `--mcp`。SDK 提供的入口与线缆语义见 [插件 SDK 接口与通信协议](plugin-sdk-protocol.md) 第 15 节，本节只讲接入顺序与代码骨架。MCP 模式与宿主的 `Content-Length` 帧协议是两条独立通道，同一进程同一时刻只走其中一种。

分流顺序（以 `Plugins/MarkReview/Runner/MarkReviewMain.swift` 现行实现为准，两条捷径都在任何 AppKit 初始化之前）：

1. 先判 `--mcp`：进入 MCP 转发器并阻塞到 stdin EOF，不得先初始化 AppKit，也不得向 stdout 写任何杂讯；
2. 其次判 `--print-manifest`：经 `ExternalPluginMainModes.printManifestIfRequested` 短路，`.printed` 直接返回、`.failed` 以退出码 `2` 结束、`.notRequested` 继续正常启动；
3. 其余才走 GUI / 宿主协议模式：先 `ignoreSIGPIPE()`，再做 `NSApplication.shared` 等 AppKit 初始化。

```swift
// main 分流节选（Plugins/MarkReview/Runner/MarkReviewMain.swift）
if arguments.contains("--mcp") {
    let done = DispatchSemaphore(value: 0)
    Task.detached {
        await MarkReviewMCP.run()
        done.signal()
    }
    done.wait()
    return
}
switch ExternalPluginMainModes.printManifestIfRequested(
    arguments: arguments,
    makeManifest: { try MarkReviewCatalog.manifest }
) {
case .printed:
    return
case .failed:
    Darwin.exit(2)
case .notRequested:
    break
}
ExternalPluginMainModes.ignoreSIGPIPE()
// 其后才是 NSApplication.shared 等 AppKit 初始化与宿主协议模式
```

MCP 一侧只需声明工具表、构造分发器并跑主循环（骨架源自 `Plugins/MarkReview/Runtime/MarkReviewMCP.swift`，工具表仅示一项、schema 仅示两项属性）：

```swift
static let tools: [ExternalMCPTool] = [
    ExternalMCPTool(
        name: "review_markdown",
        description: "在 Mark Review 桌面应用中打开 Markdown 内容或 Markdown 文件（完整支持数学公式、Mermaid 与 PlantUML 渲染），供用户阅读、编辑，并选择「确认通过」或「提出修改」。",
        inputSchema: .object([
            "type": .string("object"),
            "properties": .object([
                "content": .object(["type": .string("string")]),
                "file_path": .object(["type": .string("string")]),
            ]),
        ])
    ),
]

static func run() async {
    ExternalPluginMainModes.ignoreSIGPIPE()
    ExternalPluginMCP.startParentWatchdog {
        Darwin.exit(0) // 回调内自行注销并退出，避免成为孤儿进程
    }
    let dispatcher = ExternalMCPDispatcher(
        serverName: "mark-review",
        serverVersion: MarkReviewCatalog.version,
        tools: tools
    ) { name, _ in
        // 骨架示意：正式接入应在此按 name 分发到真实业务并返回文本结果；
        // Mark Review 的现行实现即完整的「先校验、确保 GUI 在线、HTTP 转发」逻辑，
        // 抛 ExternalMCPToolError 会被映射为 isError 文本结果。
        throw ExternalMCPToolError("业务尚未实现：\(name)")
    }
    await ExternalPluginMCP.run(dispatcher: dispatcher)
}
```

输出与错误纪律：stdout 在 MCP 分支只允许逐行 MCP 消息，诊断必须走 stderr——这与第 11 节工具 CLI「成功走 stdout、失败走 stderr」的分发面纪律是同一原则在插件进程内的对应物，但 MCP 下 handler 抛错不是进程失败，而是返回 `isError` 文本结果；未知方法回 JSON-RPC `-32601`，通知不回包，细节见协议第 15 节。主循环顺序处理消息，长耗时调用期间后续请求排队，不要在 handler 里假设并发响应。打包本身不变：`package`/`verify` 仍按第 6、7 节口径校验清单与入口文件，MCP 分支只是入口程序在运行时多认一个启动参数。

## 4 校验：`validate`

```bash
mactool-plugin validate ./my-plugin
mactool-plugin validate docs/examples
```

第二条是对本仓随附声明式示例的校验：从仓库根目录执行应直接通过（`docs/examples/` 只含 `manifest.json`、`workflows/main.json` 与 `plugin.lock`）。

校验管线依次为：严格 JSON 解析（拒绝重复键、非法 UTF-8、非有限数字、尾随内容与越界负载）→ 冻结清单 Schema（未知字段拒绝、定位到 JSONPath）→ 强类型解码 → 语义校验（版本、ID 冲突、引用存在性、路径包根约束、入口存在性）。声明式插件还会连带校验工作流文件的内容（已声明命令引用、节点依赖无环、参数引用形式等）。入口存在性规则：`process` 校验每个声明入口文件存在且非目录；`declarative` 校验工作流路径文件存在；`inProcess` 无文件入口，成功摘要中 `entries` 为 `-`。符号链接解析后逃出包根也会被拒绝。

成功摘要（退出 `0`）：

```text
validate: ok <插件ID>@<插件版本> execution=<inProcess|process|declarative> entries=<入口相对路径逗号列表，或 ->
```

## 5 清单与工作流文件结构

字段以代码模型为准。顶层必填：`manifestVersion`（整数，现为 `1`）、`id`（命名空间 ID）、`name`（非空、最长 64 码点）、`version`（语义化版本字符串）、`hostAPI`（版本范围字符串）、`execution`（对象，见下表）。可选顶层字段：`platform`、`activation`、`capabilities`、`requires`、`provides`、`contributions`，缺省分别为空。未知顶层字段会被 Schema 层拒绝并定位。

| 字段 | 结构 | 规则要点 |
| --- | --- | --- |
| `platform` | `{"os": 必填, "minimumVersion": 可选}` | `os` 为小写 ASCII 字母；`minimumVersion` 为数字与点号组成的版本串 |
| `activation` | 字符串数组 | 每项只允许 `onStartup`、`onCommand:<命令ID>`、`onService:<契约ID>` |
| `capabilities` | `[{"id", "purpose", "destinations"?}]` | 能力 ID、`purpose` 非空；`destinations` 最多 64 项 |
| `requires` | `[{"contract", "versionRange", "optional"?}]` | 服务依赖；`optional` 缺省为 `false` |
| `provides` | `[{"contract", "contractVersion", "providerID", "capabilities"?}]` | 服务提供声明；能力须已在 `capabilities` 中声明 |
| `contributions.commands[]` | `{"id", "title", "inputSchema", "outputSchema", "effect"?, "timeoutMs"?, "maxConcurrency"?}` | `effect` 只允许 `pure`、`localMutation`、`remoteMutation` |
| `contributions.menus[]` | `{"location", "command"}` | `command` 必须引用本清单已声明的命令 |
| `contributions.settings[]` | `{"route", "title", "schema"}` | 设置路由与标题非空；`schema` 的 `default` 只作元数据，由配置层显式应用 |
| `contributions.workflows[]` | `{"path"}` | 包内相对路径，受包根约束 |

命名空间 ID 的通用规则：ASCII 小写字母、数字、点号与连字符分段，最长 128 字节，空段、路径分隔符、大写与下划线拒绝；但入口符号与模块名走 Swift 标识符规则（字母或下划线开头，其后允许字母、数字与下划线）。

`execution` 三种模式各自只接受自己的字段，交叉字段明确拒绝（类别 `fieldNotAllowedForMode`）：

| 模式 `mode` | 字段 | 约束 |
| --- | --- | --- |
| `inProcess` | `module?`、`entrySymbol?` | Swift 标识符风格，最长 256 字节 |
| `process` | `protocolVersion`（必填整数）、`entrypoints`（必填非空映射） | 入口键为小写平台键（如 `macos-arm64`）；入口值为包内相对路径 |
| `declarative` | `workflowPath?`、`workflowInline?` | 两者至少提供其一；`workflowPath` 受包根约束 |

输入与输出 `schema` 为受限 JSON Schema 子集（对象、数组、基本类型、必填、枚举、长度与数值约束；禁止远程引用），字符串长度按 Unicode 码点计。随附示例中命令的读写 schema 均为：对象、禁止额外属性、必填 `text`、属性 `text` 为字符串且 `maxLength` 为 `100000`。

工作流文件字段：顶层必填 `workflowVersion`（整数，现为 `1`）、`id`（命名空间 ID）、`nodes`（对象数组，1 至 256 项）；可选 `inputSchema`、`outputSchema`。节点必填 `id` 与 `type`；可选 `command`、`params`、`dependsOn`、`errorPolicy`（只允许 `abort`、`continue`）、`timeoutMs`。当前节点类型只有 `command`，该类节点必须带 `command`（引用命令 ID）；`params` 值可为字面量，或形如 `${node.<节点ID>.output}` 的节点输出引用——被引节点必须存在、不得自引、不得跳号式虚构。节点 ID 非空、可见 ASCII、最长 128 字节，且在工作流内唯一；`dependsOn` 不得悬挂、不得成环。

## 6 打包：`package`

```bash
mactool-plugin package ./my-plugin ./my-plugin-dist
mactool-plugin package ./my-plugin ./my-plugin-dist --arch macos-arm64
mactool-plugin package ./my-plugin ./my-plugin-dist --arch=macos-arm64
```

打包先用与 `validate` 相同的口径校验源目录，再把文件树复制到输出目录，并在输出目录根写入 `integrity.json`（登记文件为相对路径、字节数、SHA-256 与种类；符号链接以链接条目登记）。要点：

- 输出目录必须不存在或为空；已存在且非空拒绝覆盖（`destinationNotEmpty`）。输出目录不能是源目录本身或其祖先；输出嵌套在源内时，其自身条目整体排除；`integrity.json` 本体不登记进自身清单。
- `--arch` 只接受单个架构字符串（字母、数字、连字符、下划线、点号），重复出现或值非法拒绝。缺省用注入的宿主架构标识：`arm64` 进程为 `macos-arm64`、`x86_64` 进程为 `macos-x86_64`、其他为 `macos-unknown`。
- 每次打包只声明一个架构（`declaredArchitectures` 单元素）。注意陷阱：若你用 `--arch arm64` 打包，随后在缺省宿主架构（`macos-arm64`）下 `verify` 会因声明架构不精确相等而失败；要么省略 `--arch` 沿用宿主缺省，要么用与验证方注入值完全一致的字符串。
- 未签名口径：默认签名闭包不产生签名，`integrity.json` 无 `publisherSignature`，成功摘要的 `signature=` 段为「未签名（开发）」。当前 CLI 没有签名参数、没有密钥接入方式，真实签名待接入。
- 输出是目录而非归档文件：输出目录内直接是 `manifest.json`、入口、工作流与 `integrity.json`。设计示例中带扩展名的单文件包名不是当前工具的行为。

成功摘要（退出 `0`）：

```text
package: ok <插件ID>@<插件版本> arch=<声明架构> files=<登记文件数> signature=<算法标识，或 未签名（开发）>
```

## 7 验签：`verify`

```bash
mactool-plugin verify ./my-plugin-dist
```

`verify` 读取包内 `integrity.json` 与 `manifest.json`，以完整性验证器核验文件登记、摘要一致性、声明架构包含宿主架构（精确字符串）、声明入口在清单内等。模式由签名是否存在自动决定——CLI 没有模式参数：

| 包内签名 | 模式 | 结果口径 |
| --- | --- | --- |
| 无 `publisherSignature` | 开发模式（`development`） | 完整性通过即成功，摘要标「开发模式未签名」，绝不冒充已验签 |
| 有 `publisherSignature` | 发布模式（`release`） | 必须经注入的验证器对规范被签名字节验签通过才成功；当前 CLI 默认验证器恒拒绝（待接入） |

验证器层面的发布模式下签名缺失会直接拒绝（诊断 `signatureMissing`）；但 CLI 的 `verify` 按「签名存在才选发布模式」派生模式，无签名恒走开发模式，所以默认 CLI 路径不会触发该拒绝，它是宿主装配以发布模式调用验证器时的口径。因此一个用真实签名工具打出的包，在默认 CLI 下 `verify` 会失败并明确报未配置验证器——这不是包损坏，而是验证面待接入。开发模式的通过也只证明完整性自洽，不证明发布者身份。

成功摘要（退出 `0`）：`verify: ok <插件ID>@<插件版本> files=<文件数> signature=<已验证签名（算法），或 开发模式未签名>`。缺少 `integrity.json` 报 `integrityMissing`；清单结构非法报 `integrityInvalid`；完整性或验签不过报 `verificationFailed`。

## 8 合规测试：`test`

```bash
mactool-plugin test
mactool-plugin test --mode native
mactool-plugin test --mode external
mactool-plugin test --mode=all
```

`--mode` 取值只有 `native`（仅原生执行器）、`external`（仅外部执行器）、`all`（双执行器同语义比对，缺省）。该命令不接受目录或套件参数，它验证的是执行器语义的内置合规夹具，不是你自己的插件：你自己的业务测试仍需自备测试工程。外部模式以子进程方式拉起工具自身的隐藏入口承载同一夹具（隐藏子命令不对开发者开放，不出现在帮助中）。

内置场景共五项，顺序固定：

| 场景 ID | 类别 | 预期 |
| --- | --- | --- |
| `echo-transform` | 回显变换 | 输出与期望变换逐字相等 |
| `permission-denied` | 权限否定 | 返回结构化的权限拒绝类别 |
| `stream-ordered-backpressure` | 流式 | 分块按序交付、`lastSeq` 一致、慢消费者不丢块 |
| `resource-roundtrip-tamper` | 资源 | 写入再读出往返一致且篡改被拒绝 |
| `timeout-hang-cancelled` | 超时 | 挂起处理器在期限内被判超时或取消 |

报告写标准输出：先是文本摘要行 `compliance: mode=<模式> passed=<通过数>/<总数> result=<PASS|FAIL>` 与逐场景行（只含执行器、通过否、失败分类、注入时钟耗时），再是结构化 JSON 报告（只含摘要：输出 SHA-256、输出字节数、流计数等，不含正文样例）。全通过时再返回 `test: ok mode=<模式> passed=<通过数>/<总数>`，退出 `0`；任一场景失败或双执行器不一致，报告输出后以类别 `verificationFailed` 收敛到标准错误，退出 `1`。失败分类枚举：`assertionMismatch`（断言不符）、`timeout`（超时）、`permission`（权限）、`stream`（流式）、`resource`（资源）、`protocol`（协议类）、`process`（进程类）。

## 9 开发重载：`dev`

```bash
mactool-plugin dev ./my-plugin
```

`dev` 先以 `validate` 同一口径校验清单，校验不过直接拒绝启动（退出 `1`）。启动成功打印 `dev: started <插件ID>@<版本> mode=<模式> generation=1 pid=<PID，或 ->`，随后阻塞等待 `SIGINT` 或 `SIGTERM`，信号到达后停会话并返回 `dev: stopped ... generation=<代次> switches=<代次切换次数>`，退出 `0`。

按执行形态分流：

| 形态 | 启动行为 | 变更重载行为 |
| --- | --- | --- |
| `process` | 无 shell 直启清单入口（入口选择优先含宿主架构标识的路径，否则取排序第一项），回传 PID；stderr 逐行入脱敏日志，stdout 仅排空防阻塞、不入日志 | 先停旧 PID 再启新进程，代次加一；启动失败不留半截活跃实例 |
| `inProcess` | 先经原生重建器构建、成功后记宿主代次 | 先重建、成功才递增代次；失败保留旧代次 |
| `declarative` | 不启进程，只记代次（PID 为 `-`） | 仅递增代次 |

清单变更（目录递归监听，事件驱动无忙轮询）触发重载时一律先重新校验：清单非法则保留旧代次继续运行、不停旧进程，错误写入有界日志（默认保留 200 条、写入前脱敏）；只有校验通过才进入上表的切换路径。重复启动会被结构化拒绝，杜绝重复实例。

诚实边界：原生形态在当前 CLI 装配下必失败——默认原生重建器是未配置实现，恒以 `unconfigured` 拒绝，工具不会冒充「已重建宿主」。真实重建须由宿主侧装配（构建并重启开发宿主）后注入。这就是本工具原生开发重载的待接入面；`process` 与声明式形态走上述真实路径。

启动或校验失败的退出码为 `1`，类别映射保持既有口径：校验失败映射为清单错误，进程与原生失败映射为带内嵌类别的 `ioFailed`。

## 10 版本锁定来源与升级

`package` 与 `new` 的版本值不是手写副本，全部派生自单一来源常量：

| 锁定项 | 值 | 派生来源 |
| --- | --- | --- |
| 协议版本 | `1` | `ProtocolVersion.v1`（`MacTool/CoreTypes/ProtocolVersion.swift`） |
| 清单版本 | `1` | `ManifestSpecVersion.v1`（`MacTool/PluginSDK/Manifest/PluginManifestModels.swift`） |
| 工作流版本 | `1` | `WorkflowSpecVersion.v1`（`MacTool/PluginSDK/Manifest/WorkflowModels.swift`） |
| 宿主 API 范围 | `>=1.0.0 <2.0.0` | 由协议主版本派生：下界 `<主>.0.0`、上界 `<主+1>.0.0`（`MacToolPluginTool/PackageToolTypes.swift`） |

`plugin.lock` 的四行（`manifestVersion`、`protocolVersion`、`hostAPI`、`workflowVersion`）即按上表生成。升级注意事项：

1. 在单一来源常量处改版本，不要只改插件的 `plugin.lock` 或清单数字；改后模板、清单与锁定文件须同步（最稳妥是重新用 `new` 生成对照并逐项对齐）。
2. 旧值会被明确拒绝：清单 `manifestVersion` 不等于当前冻结值报不支持，工作流 `workflowVersion` 不等于当前冻结值报不支持；`process` 清单的 `protocolVersion` 只用于协议衔接，`inProcess` 与声明式模板清单不带该字段（交叉字段会被拒绝）。
3. `hostAPI` 是 VersionRange 表达式：空格分隔的比较器 AND 组合，支持 `>=`、`>`、`<=`、`<`、`=` 或裸版本；`^`、`~`、`*`、`||`、逗号等语法明确拒绝；带预发布段的版本须被同核心三元组且自身带预发布的比较器显式命中。
4. 改完重新跑 `validate` 与（如适用）`test`；漂移核查清单见兼容矩阵末节。

## 11 错误输出纪律

开发者只需记住分发面纪律：失败一律走标准错误、退出 `1`，成功走标准输出、退出 `0`。工具不回显绝对路径、不回显参数原文、不回显文件正文与凭据；失败为固定格式 `error: [<类别>] <类别化诊断>`，未预期失败更只输出固定文案 `[ioFailed] 工具内部错误`，不带底层错误描述。

类别共十三类（`PackageToolError`）：`argumentError`（参数错误，诊断为固定文案不回显原文）、`unknownCommand`（未知子命令）、`directoryNotFound`、`notDirectory`、`missingManifest`（缺 `manifest.json`）、`invalidManifest`（清单非法，载荷为 JSONPath 与失败类别，如 `$... [invalidValue]（共 N 项）`）、`invalidPath`（包路径约束违反）、`missingEntrypoint`（入口不存在，载荷为包根相对路径）、`destinationNotEmpty`（输出已存在且非空）、`integrityMissing`、`integrityInvalid`、`verificationFailed`（含开发会话错误与合规测试失败的收敛）、`ioFailed`（读写失败，载荷为相对路径或固定文案）。

排障口径：先看标准错误首个 `[类别]`，清单类再看 JSONPath 定位字段类别，不要指望输出给出本机绝对路径或原文样例——这是刻意设计而非缺失。`dev` 的日志面板数据同样走脱敏后留存，密钥形态不入存。

## 12 从零到交付的走查

以随附声明式示例在仓库根目录走一遍（输出目录用占位名替换）：

```bash
mactool-plugin validate docs/examples
mactool-plugin package docs/examples <outDir>
mactool-plugin verify <outDir>
mactool-plugin test --mode all
```

期望：`validate` 报 `execution=declarative` 且 `entries=workflows/main.json`；`package` 报 `files=3 signature=未签名（开发）`（三文件为 `manifest.json`、`plugin.lock`、`workflows/main.json`，`integrity.json` 本体不计数）；`verify` 在当前宿主架构下以开发模式通过并标「开发模式未签名」；`test` 五场景全通过退出 `0`。

新建声明式插件同理把第一步换成 `mactool-plugin new <outDir> --template declarative`；新建 Swift 插件把模板换为 `swift`，其后先 `validate`（`entries=-`）、再编辑业务后 `package` 与 `verify`。原生形态的真实构建与宿主装配不在本工具 CLI 的已实现面（见第 1、9 节的待接入标注），不要把开发模式 `verify` 的通过理解为发布就绪。
