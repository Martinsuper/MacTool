# MacTool 插件设计开发与测试规范

> 配套详细设计 · 已审阅通过 · 2026-12-09  
> 上位设计：[插件化架构设计](plugin-architecture.md)

**一个插件由清单、业务模块、执行入口、界面贡献和测试组成。** 开发者只对 SDK 与服务契约编程，宿主负责发现、授权、调度和资源回收。

本文定义 SDK 1.0、开发工具与测试工具的目标契约。示例类型及 `mactool-plugin` 命令是需交付的工具规范，不表示仓库已有对应实现。以下先解释插件实现原理，再展开 SDK、开发与测试细节。

## 1 插件实现原理与工作过程

**插件机制依靠四件事：统一契约、清单描述、运行时绑定、执行器调用。** 宿主事先实现通用扩展点，插件声明要提供哪些功能，并提交符合契约的处理代码；宿主据此生成入口，再把用户操作路由到插件。

### 1.1 宿主怎样识别和绑定插件

```plantuml
@startuml
left to right direction
skinparam componentStyle rectangle
package 插件包 {
  artifact "清单\n声明命令、UI 与服务" as Manifest
  component "插件实现\nHandler 与业务逻辑" as Implementation
}
package 宿主 {
  component "安装发现与清单校验" as Discovery
  database "描述注册表\n命令 ID → 插件与执行方式" as Descriptors
  component "菜单、表单和设置渲染" as UI
  database "运行绑定表\n命令 ID → 活跃处理器" as Bindings
  component 命令路由 as Router
}
Manifest --> Discovery
Discovery --> Descriptors
Descriptors --> UI
UI --> Router : 用户触发命令
Router --> Descriptors : 查所有者与激活条件
Implementation --> Bindings : 激活成功后绑定
Router --> Bindings : 找到处理器并执行
@enduml
```

| 机制    | 实际作用                        |
| ----- | --------------------------- |
| 清单描述  | 告诉宿主插件是谁、提供什么、何时启动、依赖哪些能力   |
| 描述注册表 | 保存静态元信息，插件不运行也能展示菜单和配置      |
| 运行绑定表 | 将命令或服务 ID 绑定到当前代次的实际处理器     |
| 类型契约  | 约定参数、结果、错误、进度和取消，双方无需访问内部对象 |

注册表是受校验的目录和路由映射，不向插件开放任意对象查询。未在清单声明的命令不能偷偷注册；声明了但没有绑定处理器的功能不能被标为可执行。

### 1.2 宿主如何执行插件代码

| 方式      | 宿主怎样调用                                       |
| ------- | -------------------------------------------- |
| 进程内原生插件 | 工厂创建实例，通过 Swift 协议调用 Handler                 |
| 独立进程插件  | 启动子进程，握手后用 JSON-RPC 发送请求，由插件 SDK 分派到 Handler |
| 声明式插件   | 宿主解释已支持的节点，按图调用已有命令，不加载自定义代码                 |

插件能独立扩展，是因为宿主认识“命令、表单、服务”等通用契约，而不必预先认识每个具体业务。新增文本工具只增加清单和处理器；新增宿主从未支持的系统能力或 UI 原语，则需要升级 SDK 和宿主，不能靠清单凭空获得。

### 1.3 一次插件调用怎样完成

```plantuml
@startuml
actor 用户 as U
participant "宿主 UI 与路由" as H
participant "插件运行时" as R
participant "插件入口与 SDK" as E
participant "业务 Handler" as B
U -> H : 选择插件命令并提交输入
H -> H : 查描述、校验输入与权限
H -> R : 获取可执行实例
alt 插件尚未激活
  R -> E : 创建实例或启动进程并握手
  E -> B : 构建业务模块
  E --> R : 返回当前代次的处理器绑定
end
R --> H : 返回命令客户端
H -> E : 执行命令与操作上下文
E -> B : 调用类型化 Handler
B --> E : 结果、错误或进度
E --> H : 直接返回或协议响应
H -> H : 校验结果与代次并更新任务
H --> U : 展示结果
@enduml
```

调用方得到的是命令或服务客户端，不是插件内部对象。进程内执行器直接调用，外部执行器编解码消息；两者遵守相同的业务契约。每次调用都有操作 ID 和取消边界，每次激活都有运行代次。

插件关闭时，宿主撤销运行绑定并回收该代次资源，静态描述和配置可以保留。独立进程退出只使其客户端失效；原生插件与宿主共享进程，不能据此获得崩溃隔离。

## 2 插件开发全景

```plantuml
@startuml
left to right direction
skinparam componentStyle rectangle
package 插件工程 {
  artifact "manifest.json\n声明身份与贡献" as Manifest
  component "PluginModule\n组装业务与处理器" as Module
  component "Domain\n纯业务逻辑" as Domain
  component "Adapter\n原生或进程入口" as Adapter
  artifact "UI 与本地化资源" as Resources
  component "Tests\n业务与契约测试" as Tests
  Adapter --> Module
  Module --> Domain
  Tests ..> Domain
  Tests ..> Module
}
component "MacTool SDK\n类型、能力、服务与测试夹具" as SDK
artifact ".mactoolplugin" as Package
component "开发宿主\n隔离配置与数据" as DevHost
Module --> SDK
Adapter --> SDK
Manifest --> Package
Adapter --> Package
Resources --> Package
Package --> DevHost
@enduml
```

| 开发者负责            | SDK 负责                 | 宿主负责                     |
| ---------------- | ---------------------- | ------------------------ |
| 业务、清单、配置、错误语义、测试 | 编解码、命令绑定、取消、能力客户端、测试夹具 | 安装、版本选择、授权、UI 渲染、任务与资源治理 |

先用一个用户动作定义插件边界，再选择执行方式。内部算法和视图是组件；只有可独立发现、选择或分发的能力才成为插件。

## 3 选择插件形态

```plantuml
@startuml
start
:明确输入、输出与副作用;
if (只组合已有命令？) then (是)
  :declarative\n声明工作流与节点参数;
else (否)
  if (需要原生视图或实时系统交互？) then (是)
    :inProcess\n与宿主共同构建的原生插件;
  else (否)
    :process\n可独立安装的插件进程;
  endif
endif
:声明贡献、能力和服务依赖;
stop
@enduml
```

| 方式  | 开发入口                           | 测试重点                 | 调试方式         |
| --- | ------------------------------ | -------------------- | ------------ |
| 原生  | Swift `NativePlugin` 与原生 UI 工厂 | MainActor、监听、窗口和资源释放 | Xcode 调试宿主进程 |
| 外部  | SDK 进程入口与 JSON-RPC             | 握手、消息、取消、异常退出        | 调试插件子进程      |
| 声明式 | 清单与工作流定义                       | 参数映射、节点授权、失败和停止      | 宿主流程跟踪器      |

外部插件可使用 Swift、Rust、Python 等语言，必须交付平台可执行入口或自包含运行环境；不假定用户预装某种解释器。原生插件的二进制更新与热替换通过宿主重新构建和启动完成。

## 4 SDK 与插件内部结构

```plantuml
@startuml
skinparam classAttributeIconSize 0
interface PluginModule {
  register(registrar)
}
interface CommandHandler {
  execute(input, context)
}
class TextToolsModule
class NormalizeCommand
class NormalizeText
class PluginContext
class PluginScope
interface SettingsAccess
interface CapabilityClient
interface ServiceClient
TextToolsModule ..|> PluginModule
NormalizeCommand ..|> CommandHandler
TextToolsModule --> NormalizeCommand : 绑定
NormalizeCommand --> NormalizeText : 调用纯逻辑
NormalizeCommand --> PluginContext : 使用
PluginContext --> PluginScope
PluginContext --> SettingsAccess
PluginContext --> CapabilityClient
PluginContext --> ServiceClient
@enduml
```

| SDK 契约             | 必须提供的行为                 |
| ------------------ | ----------------------- |
| `PluginModule`     | 注册声明过的处理器；不启动监听、不修改用户数据 |
| `CommandHandler`   | 校验输入，调用领域逻辑，返回类型化结果     |
| `PluginContext`    | 提供插件身份、运行代次、配置及明确依赖     |
| `OperationContext` | 提供操作 ID、调用者、期限、取消和进度    |
| `PluginScope`      | 跟踪令牌、任务、窗口及服务和文件租约      |
| `SettingsAccess`   | 读取配置快照、校验写入、订阅版本变化      |
| `CapabilityClient` | 申请已声明的系统能力，返回可回收令牌      |
| `ServiceClient`    | 按契约与配置 ID 调用选定 Provider |
| `PluginTestKit`    | 模拟宿主、虚拟时钟、假能力、传输和资源计数   |

Module 只组装，Handler 只协调，Domain 只计算。业务代码不读取宿主单例、不接触其他插件实现。SDK 包含稳定类型和协议；宿主内部 Controller 不属于公开 API。

## 5 完整示例的功能边界

文本整理插件接收用户输入的文本，统一换行、移除每行两端的空格和制表符，并可合并行内连续空格。结果由宿主展示，插件不自动读写系统剪贴板。

```plantuml
@startuml
actor 用户 as U
participant "宿主命令面板" as H
participant "插件处理器" as P
participant "配置快照" as S
participant "NormalizeText" as D
U -> H : 选择整理文本并填写输入
H -> H : 按 schema 校验
H -> P : 执行命令与操作上下文
P -> S : 读取一次配置
S --> P : 配置值与版本
P -> D : text 与生效选项
D --> P : text 与 changed
P --> H : 返回类型化结果
H --> U : 显示预览与宿主复制动作
@enduml
```

| 项目  | 精确定义                                                      |
| --- | --------------------------------------------------------- |
| 输入  | `text` 必填，最多 100000 个 Unicode 码点；`collapseSpaces` 可覆盖默认配置 |
| 换行  | CRLF 和单独 CR 转为 LF，保留换行数和尾部换行                              |
| 空白  | 每行只裁剪 ASCII 空格与制表符；启用合并时，将行内连续二者替换为一个空格                   |
| 保留  | 不改动中文、表情、其他 Unicode 空白和空行数量                               |
| 输出  | `text` 为整理结果，`changed` 表示与原输入是否不同                         |
| 副作用 | 纯计算，可取消、可重试；宿主复制动作由用户点击触发                                 |

### 5.1 插件清单

```json
{
  "manifestVersion": 1,
  "id": "com.example.text-tools",
  "name": "文本整理",
  "version": "1.0.0",
  "hostAPI": ">=1.0.0 <2.0.0",
  "execution": {
    "mode": "process",
    "protocolVersion": 1,
    "entrypoints": {
      "macos-arm64": "bin/macos-arm64/text-tools",
      "macos-x86_64": "bin/macos-x86_64/text-tools"
    }
  },
  "platform": { "os": "macos", "minimumVersion": "14.0" },
  "activation": ["onCommand:com.example.text-tools.normalize"],
  "capabilities": [],
  "requires": [],
  "provides": [],
  "contributions": {
    "commands": [{
      "id": "com.example.text-tools.normalize",
      "title": "整理文本",
      "inputSchema": {
        "type": "object",
        "additionalProperties": false,
        "required": ["text"],
        "properties": {
          "text": { "type": "string", "maxLength": 100000 },
          "collapseSpaces": { "type": "boolean" }
        }
      },
      "outputSchema": {
        "type": "object",
        "additionalProperties": false,
        "required": ["text", "changed"],
        "properties": {
          "text": { "type": "string", "maxLength": 100000 },
          "changed": { "type": "boolean" }
        }
      }
    }],
    "menus": [{
      "location": "tools",
      "command": "com.example.text-tools.normalize"
    }],
    "settings": [{
      "route": "com.example.text-tools.general",
      "title": "文本整理",
      "schema": {
        "type": "object",
        "additionalProperties": false,
        "properties": {
          "collapseSpaces": { "type": "boolean", "default": true }
        }
      }
    }]
  }
}
```

命令需要输入时，宿主从输入 schema 生成表单，用户提交后才执行。静态设置直接读取配置存储；缺少字段时配置层显式应用默认值，JSON Schema 的 `default` 不视作自动写入。

输入、输出及设置采用 JSON Schema 2020-12 的受限子集：对象、数组、基本类型、必填、枚举和长度数值约束；禁止远程 `$ref`。Schema 校验与 SDK 解码共同执行，JSON 字符串长度按 Unicode 码点计算，与帧的 UTF-8 字节额度分别限制。

设置表单另支持仅影响呈现、不参与校验的扩展元数据键：`title`/`description` 展示标题与说明，`x-fieldOrder` 字段顺序，`x-enumTitles` 枚举选项标题，`x-group` 字段分组标题，`x-widget` 偏好控件（`segmented` 仅枚举、`slider` 仅有上下界的数值、`textarea` 仅字符串，不兼容时清单拒绝），`x-density` 行密度（`regular`/`compact`，根 schema 声明对全表生效），`x-icon` 字段行 SF Symbol 图标名，`x-visibleWhen` 显隐条件（`{"field": "<同级字段>", "equals": <值>}`，草稿值相等时字段可见，隐藏字段的值仍随表单提交保留）。布局与控件外观由宿主按共享设计系统渲染，插件不直接提供样式代码。

### 5.2 领域逻辑示例

以下为独立于 SDK 的 Swift 实现：

```swift
import Foundation

struct NormalizeResult: Equatable {
    let text: String
    let changed: Bool
}

func normalizeText(_ source: String, collapseSpaces: Bool) -> NormalizeResult {
    let canonical = source
        .replacingOccurrences(of: "\r\n", with: "\n")
        .replacingOccurrences(of: "\r", with: "\n")
    let trimSet = CharacterSet(charactersIn: " \t")
    let output = canonical.components(separatedBy: "\n").map { line in
        let trimmed = line.trimmingCharacters(in: trimSet)
        return collapseSpaces
            ? trimmed.replacingOccurrences(of: "[ \t]+", with: " ",
                                           options: .regularExpression)
            : trimmed
    }.joined(separator: "\n")
    return NormalizeResult(text: output, changed: output != source)
}
```

Handler 先检查取消，校验长度，再读取一次配置快照；生效选项为“本次显式参数优先，否则配置默认值”。将计算提交到工作执行域，返回前再次检查取消和运行代次。空字符串合法，错误类型不使用空结果代替。

## 6 生命周期与资源接口

```plantuml
@startuml
participant 宿主运行时 as H
participant 插件模块 as M
participant 资源作用域 as S
H -> M : 注册描述与工厂
note right of M : 无系统副作用
H -> M : activate(context)
M -> S : 绑定处理器与申请资源
S --> M : 注册令牌与租约
H -> M : execute(input, operation)
M --> H : 进度与结果
H -> H : 关闭新调用入口
H -> M : deactivate(reason)
M -> S : 取消任务并归还资源
H -> S : 兜底回收与残留检查
@enduml
```

| 阶段    | 插件约束                        |
| ----- | --------------------------- |
| 构造与注册 | 只创建对象与绑定声明，不访问用户数据或启动 Timer |
| 激活    | 注册运行处理器、订阅必要状态；部分失败时允许完整撤销  |
| 执行    | 所有任务属于操作或插件作用域，禁止遗失的后台任务    |
| 停用    | 可重复调用，取消并等待任务，释放令牌，提交必要状态   |
| 再激活   | 新实例、新代次；不能复用已经失效的句柄或回调      |

静态快捷键绑定由宿主托管，休眠插件可被快捷键激活；插件创建的动态热键、监听和窗口属于运行作用域。取消令牌不能强制结束同步代码，长循环和分块工作必须主动检查取消。

## 7 服务插件怎样实现

```plantuml
@startuml
left to right direction
skinparam componentStyle rectangle
component 调用方插件 as Caller
interface "服务契约与版本" as Contract
component 服务注册表 as Registry
component Provider处理器 as Handler
component 配置与凭据代理 as Config
component 本地引擎或网络客户端 as Backend
Caller --> Contract
Contract --> Registry : 按能力与配置解析
Registry --> Handler
Handler --> Config
Handler --> Backend
@enduml
```

Provider 在 `provides` 中声明契约 ID、契约主版本、能力和自身 ID；调用方在 `requires` 中声明所需范围及是否可选。处理器使用 SDK 服务上下文，不把视图对象、私有连接或凭据返回调用方。

| 适配内容 | 实现要求                | 必测场景            |
| ---- | ------------------- | --------------- |
| 配置   | 账户与实现分离，普通字段和凭据字段分开 | 缺项、无效端点、密钥失效    |
| OCR  | 图像句柄输入，返回文本与统一坐标定义  | 空结果、多语言、旋转与坐标换算 |
| 翻译   | 增量内容保序，恰好一次完成或失败    | 拆包、取消、半途断流、重复完成 |
| 上传   | 进度与最终结果分离，副作用分类明确   | 远端成功但回包丢失、结果未知  |
| 资源   | 每次调用租用输入，结束归还租约     | 文件失效、大图额度、插件崩溃  |

输入句柄在操作期限内有效。需要继续持有时申请新租约，不把临时路径写入长期数据。网络服务只请求声明的目的地，日志不记录请求正文和凭据；本机扩展的显式信任边界仍按上位架构执行。

## 8 外部进程入口与通信

```plantuml
@startuml
participant 宿主 as H
participant SDK传输层 as T
participant 插件模块 as P
H -> T : initialize 身份与协议
T -> T : 核对清单并协商版本
T --> H : 能力与契约确认
H -> T : activate
T -> P : 创建上下文与处理器
H -> T : command.execute
T -> P : 类型化输入与操作上下文
P --> T : 类型化结果
T --> H : JSON-RPC 响应
H -> T : task.cancel 或 deactivate
T -> P : 传播取消与清理
@enduml
```

| 项目   | SDK 必须处理                                           |
| ---- | -------------------------------------------------- |
| 帧    | `Content-Length` 为 UTF-8 字节数，处理半帧和多帧，不假定一次读取就是一条消息 |
| 双向调用 | 等待宿主能力响应时继续读取消息，不能阻塞整个消息循环                         |
| 关联   | 请求 ID、操作 ID、代次分别校验；每次调用返回一次最终响应                    |
| 生命周期 | 初始化成功后才能激活，激活后才能接收业务请求                             |
| 取消   | `task.cancel` 幂等；先确认已发生副作用再分类结果，避免错误重试             |
| 日志   | stdout 只写协议，日志写 stderr；日志输出有额度                     |
| 数据   | 最大 1 MiB 帧，最大 256 KiB 原始块，每资源最多四块在途                |
| 退出   | stdin 结束或宿主断开后停止任务、清理并退出，不遗留后台子进程                  |

SDK 统一封装传输，开发者通常只写 Handler。其他语言可实现相同协议，但必须运行同一套合规夹具。JSON-RPC 是通用封装，`task.cancel` 等方法与状态语义属于 MacTool 协议。

## 9 工程模板与本地开发

```text
text-tools/
  manifest.json
  Package.swift
  Sources/
    Domain/                 纯逻辑与值类型
    PluginModule/           Handler、配置与服务实现
    ProcessEntry/           SDK 进程入口
  Resources/
    locales/
  Tests/
    DomainTests/
    ModuleTests/
    ProtocolTests/
    Fixtures/
  plugin.lock               SDK、契约和工具版本
  dist/                     打包输出
```

原生模板使用 `NativeEntry` 与可选 `PluginUI`，声明式模板使用 `workflow.json`。`plugin.lock` 记录可复现的版本，构建工具依据锁定内容解析依赖。

```plantuml
@startuml
start
:创建模板并定义输入输出;
:编写清单与业务逻辑;
:运行单元测试和契约测试;
:构建并链接到隔离开发宿主;
:交互调试与故障注入;
:构建插件包并进行安装验收;
stop
@enduml
```

以下是 `mactool-plugin` 开发工具的命令设计：

```sh
mactool-plugin new text-tools --template process-swift
mactool-plugin validate .
mactool-plugin test . --suite unit,contract
mactool-plugin dev . --profile text-tools-dev
mactool-plugin test . --suite integration --profile text-tools-dev
mactool-plugin package . --architectures arm64,x86_64 --output dist
mactool-plugin verify dist/com.example.text-tools-1.0.0.mactoolplugin
```

| 工具         | 成功标准                             |
| ---------- | -------------------------------- |
| `new`      | 生成清单、入口、业务模块和有意义的示例测试            |
| `validate` | 校验 schema、ID、引用、能力、版本、资源和入口      |
| `test`     | 生成按场景归类的报告；契约失败或资源残留使退出码非零       |
| `dev`      | 使用独立 profile，显示插件 PID、日志、命令与资源数量 |
| `package`  | 编译目标入口，收集资源，生成确定的文件清单和内容摘要       |
| `verify`   | 校验包、入口架构、签名、清单引用和完整性             |

开发 profile 使用独立偏好、凭据服务标识、数据库和包目录，不读写生产插件数据。默认用假剪贴板和模拟输入，真实系统集成须显式开启，避免测试向其他应用粘贴或发送按键。

外部插件修改后，开发工具先停旧进程、递增代次，再启动新进程；静态清单修改重新校验贡献。原生插件重新构建并启动开发宿主；不承诺进程内代码热替换。UI 资源可重新渲染，但不得绕过版本与字段校验。

## 10 分层测试设计

```plantuml
@startuml
top to bottom direction
rectangle "端到端验收\n真实插件包与用户流程" as E2E
rectangle "集成测试\n隔离宿主、进程、配置与权限" as Integration
rectangle "SDK 契约测试\n命令、服务、协议与资源" as Contract
rectangle "单元测试\n纯逻辑、边界输入与配置优先级" as Unit
E2E --> Integration
Integration --> Contract
Contract --> Unit
@enduml
```

| 测试层 | 使用什么环境             | 验证什么            | 不替代什么     |
| --- | ------------------ | --------------- | --------- |
| 单元  | 无宿主、无真实系统能力        | 算法、配置和错误分类      | 进程、UI、TCC |
| 模块  | TestKit 注入假能力      | Handler、取消、配置快照 | 真实服务可用性   |
| 契约  | 原生执行器或 SDK Harness | schema、响应、进度、清理 | 用户交互验收    |
| 集成  | 隔离宿主与真实子进程         | 安装、路由、重启和升级     | 真实账户与授权行为 |
| 端到端 | 测试账户与交互桌面          | 权限、窗口、热键、完整结果   | 纯逻辑边界覆盖   |

TestKit 注入虚拟时钟、受控任务调度、临时存储、假网络和资源计数器。取消与超时测试通过测试屏障推进，不依赖实际睡眠。每个测试结束断言活跃任务、订阅和租约归零。

### 10.1 示例单元测试

```swift
import XCTest
@testable import Domain

final class NormalizeTextTests: XCTestCase {
    func testNormalizationPreservesLineStructureAndUnicode() {
        let result = normalizeText(" 你好\t  世界\r\n\r\n🙂 \r\n",
                                   collapseSpaces: true)
        XCTAssertEqual(result.text, "你好 世界\n\n🙂\n")
        XCTAssertTrue(result.changed)
    }

    func testDisabledCollapsePreservesInnerSpaces() {
        XCTAssertEqual(normalizeText(" a  b \n", collapseSpaces: false).text,
                       "a  b\n")
    }

    func testAlreadyNormalizedTextIsUnchanged() {
        XCTAssertFalse(normalizeText("你好\n🙂", collapseSpaces: true).changed)
    }
}
```

补充参数化用例覆盖空文本、单独 CR、连续制表符、尾部换行、组合字符、100000 码点边界及超限拒绝。模块测试另验证显式参数覆盖配置、单次快照、取消后不返回成功。

### 10.2 插件合规矩阵

| 场景                    | 预期结果               |
| --------------------- | ------------------ |
| 清单缺字段、重复 ID、未知贡献      | 执行代码前拒绝，错误定位到字段    |
| 请求半帧、连帧、非法 UTF-8、超大长度 | 正确拆帧或拒绝，不无限分配内存    |
| 不支持协议、身份不符、未激活执行      | 拒绝连接或调用，不绑定业务处理器   |
| 启动半途失败、连续启停           | 部分资源回收，无重复注册       |
| 执行中取消、停用、进程崩溃         | 无迟到结果污染；无可见任务与租约泄漏 |
| 能力拒绝、撤回、句柄过期          | 返回明确错误，不换服务、不越权重试  |
| 进度暴增、流式拆包、重复终态        | 背压有效；正文不丢失；终态不重复   |
| 上传远端完成后断流             | 结果未知，禁止自动重放副作用     |
| 版本更新失败、schema 不兼容     | 包和数据一致，恢复可重复执行     |
| 未启用时打开菜单与设置           | 不启动插件进程或后台监听       |

## 11 从调试到问题定位

```plantuml
@startuml
left to right direction
artifact "失败用例或用户操作" as Input
component "操作 ID 与运行代次" as ID
component "结构化日志与事件时间线" as Timeline
component "资源与任务快照" as Snapshot
artifact "脱敏诊断包与复现夹具" as Bundle
Input --> ID
ID --> Timeline
ID --> Snapshot
Timeline --> Bundle
Snapshot --> Bundle
@enduml
```

开发工具显示命令输入摘要、状态、耗时、插件 PID 和资源计数。默认隐藏正文与凭据；完整内容只允许开发者用合成测试数据显式采集。

| 现象        | 首先检查                           |
| --------- | ------------------------------ |
| 插件不出现     | 清单校验、安装来源、贡献 ID 和宿主版本范围        |
| 菜单存在但无法执行 | 表单是否完成、授权、服务选择、激活错误            |
| 外部请求卡住    | 消息循环是否读写解耦、期限、帧长度和 stdout 日志污染 |
| 停用后仍耗资源   | 作用域快照、未等待任务、回调代次、子进程           |
| 更新后配置异常   | 配置快照版本、schema 升级、包数据切换日志       |

真实热键、输入监听和 TCC 必须在隔离测试账户中人工或交互验收。模拟权限通过只证明降级逻辑，不能声明系统授权流程已通过。

## 12 CI 与发布验收

```plantuml
@startuml
start
:校验清单与锁定依赖;
:构建受支持平台入口;
:执行单元与 SDK 契约测试;
:执行进程、更新与异常集成测试;
:打包并校验内容摘要与签名;
:验证干净 profile 安装和用户流程;
:生成版本说明与合规报告;
stop
@enduml
```

| 发布门槛 | 通过条件                         |
| ---- | ---------------------------- |
| 契约兼容 | 最低声明 SDK 与最新兼容 SDK 的合规测试均通过  |
| 平台兼容 | 所有声明 CPU 与系统范围有对应构建或验收记录     |
| 可复现  | 清单、依赖锁定和输出摘要可追溯；包内无开发路径和测试凭据 |
| 停用可靠 | 正常清理无残留；崩溃不影响宿主，失败可诊断        |
| 更新可靠 | 旧版本数据升级、失败恢复、卸载保留数据均符合契约     |
| 用户结果 | 输入、配置、权限拒绝、输出和取消路径符合示例用例     |

Provider 的真实网络验收使用专属测试账户和有限权限凭据，与离线 CI 分开；断言请求副作用和对象清理，不把 Mock 成功当成线上兼容证明。

插件版本、兼容范围、能力变更、数据 schema 与已知限制写入版本说明。新增能力需重新授权；不兼容契约提高主版本并调整声明范围，不能只更新插件展示版本。

## 13 一个插件的交付物

| 交付物   | 内容                           |
| ----- | ---------------------------- |
| 插件源码  | Domain、Module、执行入口或声明式流程     |
| 接口描述  | 清单、输入输出 schema、设置及服务契约       |
| 运行资源  | 本地化、图标、对应架构入口                |
| 自动验证  | 单元、模块、协议及合规测试，故障与更新夹具        |
| 发布包   | `.mactoolplugin`、完整性信息、发布者签名 |
| 使用与诊断 | 示例输入输出、能力用途、取消行为、版本说明及测试报告   |

验收以“独立安装并完成用户用例、独立停用并释放资源”为闭环。开发完成不只意味着入口可执行，还包括错误、取消、版本兼容和数据恢复行为可验证。
