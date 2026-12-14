# MacTool 插件 SDK 接口与通信协议

> 接口详细设计 1.0 · 已审阅通过 · 2026-12-09  
> 上位设计：[插件架构](plugin-architecture.md) · [开发与测试规范](plugin-development.md)

**SDK 定义插件开发者怎样调用，通信协议定义同一次调用怎样跨进程。** 两者共享命令、服务、错误、取消及资源语义；原生插件直接调用 Swift 接口，外部插件通过执行器代理调用。

本文是目标接口规范，示例签名、消息、额度和测试向量是实现依据，不代表已经存在对应 SDK；第 15 节所述 SDK MCP 入口除外，该入口已实现。以下先给出整体映射，再细化接口与消息。

## 1 总体接口映射

```plantuml
@startuml
left to right direction
skinparam componentStyle rectangle
component "调用方\n宿主 UI 或业务插件" as Caller
interface "类型化命令与服务客户端" as Client
component "调用内核\n校验、授权、任务与代次" as Kernel
component 原生执行器 as Native
component 进程执行器 as Process
component "NativePlugin\nSwift Handler" as Local
component "JSON-RPC 传输\n插件 SDK 与 Handler" as Remote
component 统一业务结果 as Result
Caller --> Client
Client --> Kernel
Kernel --> Native
Kernel --> Process
Native --> Local
Process <--> Remote
Local --> Result
Remote --> Result
@enduml
```

| 业务动作   | Swift SDK                          | 进程协议                         |
| ------ | ---------------------------------- | ---------------------------- |
| 绑定实现   | `PluginModule.register`            | 激活阶段创建 Module，返回绑定清单         |
| 生命周期   | `NativePlugin.activate/deactivate` | `plugin.activate/deactivate` |
| 执行命令   | `CommandHandler.execute`           | `command.execute`            |
| 调用服务   | `ServiceProvider.invoke`           | `service.invoke`             |
| 使用系统能力 | `CapabilityClient.request`         | `capability.request`         |
| 流式正文   | `OperationEvents.append`           | `stream.append` 请求与确认        |
| 进度     | `OperationEvents.progress`         | `task.progress` 通知           |
| 取消     | `OperationCall.cancel`             | `task.cancel` 请求与确认          |
| 读写数据   | `ResourceAccess`                   | `resource.*`                 |

内核统一生成操作上下文、校验输入输出并裁决终态；传输层不自行决定上传是否成功或是否可以重试。

## 2 身份与数据类型

```plantuml
@startuml
skinparam classAttributeIconSize 0
class PluginIdentity {
  pluginID
  pluginVersion
}
class RuntimeIdentity {
  sessionID
  generation
}
class OperationIdentity {
  operationID
  parentOperationID
}
class RPCIdentity {
  requestID
}
PluginIdentity "1" -- "多次激活" RuntimeIdentity
RuntimeIdentity "1" -- "多个操作" OperationIdentity
OperationIdentity "1" -- "多个请求" RPCIdentity
note bottom of RPCIdentity
一个业务操作可包含主请求、能力请求、
数据分块、流式确认和取消请求。
end note
@enduml
```

| 字段                      | 类型与作用                      | 谁生成     |
| ----------------------- | -------------------------- | ------- |
| `pluginID`              | 稳定命名空间字符串；显示名称不参与路由        | 清单      |
| `sessionID`             | 每条进程连接唯一的随机不透明字符串          | 宿主      |
| `generation`            | 每次激活唯一的不透明字符串；原生实例同样具备     | 宿主运行时   |
| `operationID`           | 一次业务调用的唯一标识                | 宿主任务协调器 |
| `parentOperationID`     | 可选；由内核核验的父操作标识             | 宿主任务协调器 |
| RPC `id`                | 宿主 `h-1`、插件 `p-1`，各自递增且不复用 | 请求发起方   |
| `resourceID`、`streamID` | 资源或流的标识，不等于任意文件路径          | 宿主代理    |

ID 一律作为字符串传输；RPC 计数器也不转成 JSON 数字。命名空间 ID 限制为 ASCII、小写、最长 128 字节，允许点和连字符分段，拒绝空段及路径分隔符。

### 2.1 基础值与版本

| 类型                | 契约                                             |
| ----------------- | ---------------------------------------------- |
| `JSONValue`       | null、布尔、字符串、有限数字、数组和字符串键对象；拒绝 NaN、Infinity、重复键 |
| 整数                | 通用 JSON 数字限定安全整数范围；更大整数在具体 schema 中用十进制字符串     |
| 时间                | 执行期限在 SDK 使用单调时钟；跨进程发送剩余毫秒预算                   |
| `SemanticVersion` | SDK、插件和服务使用主次修订版本；预发布版本需显式匹配                   |
| `ProtocolVersion` | 整数主版本；1.0 协议的 `protocolVersion` 为 `1`          |
| `JSONSchema`      | 按开发规范限定的 JSON Schema 2020-12 子集，禁止远程引用         |

业务输入与输出拒绝 schema 不允许的字段；控制消息允许忽略非必需的新增字段。未知必需特性必须协商失败，不能默默忽略。

## 3 插件模块与生命周期接口

```plantuml
@startuml
participant 运行时 as Runtime
participant 注册事务 as Registrar
participant 插件实例 as Plugin
participant Module与Handler as Module
Runtime -> Registrar : 为本代次开启暂存
Runtime -> Module : register(registrar)
Module -> Registrar : 绑定命令和服务实现
Runtime -> Plugin : activate(context)
alt 全部成功
  Runtime -> Registrar : 校验完整性并提交
else 任一步失败
  Runtime -> Plugin : deactivate(activationFailed)
  Runtime -> Registrar : 撤销绑定并回收作用域
end
@enduml
```

以下 Swift 代码展示公开签名；辅助类型按本节及后续表格定义，初始化器与内部实现省略。

```swift
@MainActor
public protocol PluginModule {
    func register(in registrar: any PluginRegistrar) throws
}

@MainActor
public protocol NativePlugin: AnyObject {
    func activate(context: any PluginContext) async throws
    func deactivate(reason: DeactivationReason) async
}

@MainActor
public protocol PluginRegistrar: AnyObject {
    func command<H: CommandHandler>(
        _ definition: CommandDefinition<H.Input, H.Output>,
        handler: H
    ) throws

    func service<P: ServiceProvider>(
        _ definition: ServiceDefinition<P.Input, P.Output>,
        provider: P
    ) throws
}

public protocol CommandHandler: Sendable {
    associatedtype Input: Codable & Sendable
    associatedtype Output: Codable & Sendable
    func execute(_ input: Input, context: OperationContext) async throws -> Output
}

public protocol ServiceProvider: Sendable {
    associatedtype Input: Codable & Sendable
    associatedtype Output: Codable & Sendable
    func invoke(_ input: Input, context: OperationContext) async throws -> Output
}
```

| 对象                 | 必须遵守                                                             |
| ------------------ | ---------------------------------------------------------------- |
| Registrar          | 每次激活专属；只接受清单已声明的 ID；提交后不可追加绑定                                    |
| Module             | 只组装 Handler，不启动系统监听、不执行业务调用                                      |
| NativePlugin       | 生命周期在 MainActor；激活可异步；失败后也允许执行清理                                 |
| Handler 与 Provider | 使用可发送值；耗时工作进入明确执行域；UI 访问通过 MainActor 能力接口                        |
| DeactivationReason | `disabled`、`idle`、`shutdown`、`update`、`activationFailed`、`fault` |

运行时在激活期间拒绝业务调用；只有绑定完整且激活成功才转为可执行。清理幂等，未激活完成的实例也必须能够清理。外部 SDK 将自身生命周期适配到相同语义，不直接将 Swift 对象传过协议。

## 4 上下文与能力接口

```plantuml
@startuml
left to right direction
skinparam componentStyle rectangle
component PluginContext as Plugin
component OperationContext as Operation
component "SettingsAccess\n配置快照与版本" as Settings
component "ServiceClients\n类型化服务依赖" as Services
component "CapabilityClient\n系统能力代理" as Capabilities
component "ResourceAccess\n句柄和数据租约" as Resources
component "PluginScope\n令牌、任务和回收" as Scope
component "NativeLifecycleAccess\n原生监听与动态热键" as Lifecycle
component "OperationEvents\n进度与流式输出" as Events
Plugin --> Settings
Plugin --> Services
Plugin --> Scope
Plugin --> Lifecycle
Operation --> Plugin
Operation --> Capabilities
Operation --> Resources
Operation --> Events
@enduml
```

| 接口                      | 核心方法                                                                     | 约束                                       |
| ----------------------- | ------------------------------------------------------------------------ | ---------------------------------------- |
| `PluginContext`         | `identity`、`settings`、`services`、`scope`、可选 `nativeLifecycle`            | 身份和允许依赖由宿主注入，不暴露宿主对象                     |
| `NativeLifecycleAccess` | `permissionStatus()`、`subscribe(descriptor:)`、`registerHotkey(binding:)` | 仅注入原生插件；只申请已声明且已获批的长期监听令牌，绑定 PluginScope |
| `OperationContext`      | `identity`、`deadline`、`checkCancellation()`                              | 记录调用者和代次；不能自行延长预算                        |
| `SettingsAccess`        | `snapshot(as:)`、`update(expectedRevision:values:)`                       | 快照含配置版本；并发写入使用预期版本比较                     |
| `CapabilityClient`      | `request(definition:input:operation:)`                                   | 校验声明、插件授权、系统权限和操作用途                      |
| `ResourceAccess`        | `create/read/write/seal/retain/release`                                  | 只使用已授权句柄；逐次检查代次与额度                       |
| `PluginScope`           | `track(token:)`、`spawn(operation:)`、`close()`                            | 禁止无归属任务；关闭后拒绝新资源                         |
| `OperationEvents`       | `progress(event:)`、`append(text:to:)`                                    | 进度可合并；正文必须确认、保序且不丢失                      |

能力调用的授权取调用方可委托权限、服务声明与宿主策略的交集。调用服务不能替调用方扩大授权；用户主动选择的 Provider 可以使用该账户已批准的服务能力，但不得把凭据返回调用方。

父操作结束、取消或超时，子操作一并收敛；1.0 不提供脱离父操作继续运行的后台调用。配置读取以一次操作的快照为准，配置变化从后续操作生效。

持续监听属于插件生命周期，不用无限期限的业务操作表示。原生插件在激活时通过 `nativeLifecycle` 检查既有权限并创建受管监听；该接口不弹授权、不执行上传或任意命令。事件触发的业务工作再由内核创建新操作。外部插件不获得原生实时监听接口，协议中的能力请求始终绑定操作。

## 5 命令和服务的类型化调用

```swift
public struct CommandDefinition<Input: Codable & Sendable,
                                Output: Codable & Sendable>: Sendable {
    public let id: CommandID
    public let inputSchema: JSONSchema
    public let outputSchema: JSONSchema
    public let effect: EffectKind
}

public protocol OperationEvents: Sendable {
    func progress(_ event: ProgressEvent) async
    func append(_ text: String, to stream: StreamID) async throws
}

public protocol OperationCall<Output>: Sendable {
    associatedtype Output: Codable & Sendable
    func result() async throws -> Output
    func cancel() async throws -> CancellationAck
}

public protocol CommandClient: Sendable {
    func start<I: Codable & Sendable, O: Codable & Sendable>(
        _ definition: CommandDefinition<I, O>,
        input: I,
        options: CallOptions
    ) async throws -> any OperationCall<O>
}

public protocol ServiceClient<Input, Output>: Sendable {
    associatedtype Input: Codable & Sendable
    associatedtype Output: Codable & Sendable
    func start(_ input: Input, options: CallOptions)
        async throws -> any OperationCall<Output>
}
```

| 定义                  | 关键字段                                                     |
| ------------------- | -------------------------------------------------------- |
| `CommandDefinition` | ID、输入输出 schema、副作用类别；并发和期限取清单策略与宿主限制                     |
| `ServiceDefinition` | 契约 ID、精确契约版本、方法 ID、输入输出 schema、副作用类别                     |
| 服务选择                | Provider ID、账户配置 ID、所需能力；解析后绑定具体版本与客户端                   |
| `EffectKind`        | `pure`、`localMutation`、`remoteMutation`；不能由插件单方面提升为可安全重试 |
| `OperationCall`     | 立即返回可取消调用句柄，`result()` 等待唯一终态；不包含可变 Handler              |
| `CallOptions`       | 申请的总期限、会话并发键和可选正文消费者；宿主生成操作 ID，不接受插件伪造                   |

客户端先校验输入，再进入激活和调度；执行后先校验输出，再交给 UI。Provider 结果也必须校验。匹配某个契约主版本后，初始化时协商到具体契约版本，不在一次操作中热切换实现。

流式服务注册消费者后再启动调用。SDK 通过有界异步通道向消费者交付正文，消费者未及时消费时向 Provider 施加背压；不能使用会丢弃正文的缓冲策略。

`start` 在内核接受并创建操作后返回句柄，不等待激活和业务结果；激活、排队或执行失败由 `result()` 返回。创建操作前的参数和授权错误直接从 `start` 抛出。正文消费者是可发送的异步回调；返回代表接收该块，抛错则终止流并取消所属操作，UI 消费者需自行切换 MainActor。

## 6 帧格式与连接处理

JSON 请求与响应封装遵循 [JSON-RPC 2.0 规范](https://www.jsonrpc.org/specification)；帧、生命周期、方法名和流控规则由本协议定义。1.0 profile 使用命名参数对象，不使用位置参数、批量请求或 `rpc.` 保留前缀。

```plantuml
@startuml
left to right direction
rectangle "字节输入\n半帧或多帧" as Input
rectangle "帧解析器\n有界头部与正文" as Parser
rectangle "消息分派\n请求、响应、通知" as Dispatcher
rectangle "业务任务\n可并发并可取消" as Tasks
rectangle "待响应映射\n按请求 ID 唤醒" as Pending
rectangle "串行写入器\n一帧不可交错" as Writer
Input --> Parser
Parser --> Dispatcher
Dispatcher --> Tasks
Dispatcher --> Pending
Tasks --> Writer
@enduml
```

```text
Content-Length: <正文 UTF-8 字节数>\r\n
\r\n
<一个 JSON 对象的 UTF-8 字节>
```

上例的 `\r\n` 表示实际 CRLF 字节。正文无 BOM，不额外添加换行；解析器按长度读取，而不是按行读取 JSON。

| 项目    | 1.0 约束                                            |
| ----- | ------------------------------------------------- |
| 头部    | ASCII，最大 8 KiB；一个 `Content-Length`，不允许重复、负数、空值或溢出 |
| 正文    | 长度为 1 至 1048576 字节；读取前检查额度，禁止按非法长度分配              |
| 编码    | 严格 UTF-8；拒绝重复 JSON 键；参数必须是对象                      |
| 请求    | `jsonrpc` 固定 `2.0`，请求 ID 是非空字符串                   |
| 响应    | ID 与对应请求相同；`result` 与 `error` 恰好出现一个              |
| 通知    | 没有 ID，不返回响应；只用于允许丢弃的进度和非关键状态                      |
| 重复 ID | 当前连接内禁止复用；重复请求视为连接违规，不重新执行业务                      |
| 边界错误  | 无法信任长度时立即断开；能定位的无效 JSON 返回解析错误后断开                 |

读取循环不等待 Handler 完成；等待宿主回调时继续解析响应、取消和健康请求。写入器串行输出完整帧，不允许两个任务的字节交错。连接关闭时一次性唤醒全部待响应者。

## 7 握手与连接状态

```plantuml
@startuml
state "已连接" as Connected
state "初始化中" as Initializing
state "已就绪" as Ready
state "激活中" as Activating
state "运行中" as Active
state "停用中" as Stopping
state "已关闭" as Closed
[*] --> Connected
Connected --> Initializing : plugin.initialize
Initializing --> Ready : 版本与身份匹配
Ready --> Activating : plugin.activate
Activating --> Active : 绑定提交成功
 Activating --> Stopping : 收到停用并取消激活
Active --> Stopping : plugin.deactivate
Stopping --> Ready : 清理完成并废弃代次
Connected --> Closed : 握手超时
Initializing --> Closed : 协商失败
Activating --> Closed : 激活失败且清理失败
Active --> Closed : 协议异常或进程退出
Stopping --> Closed : 停用超时
Ready --> Closed : 释放进程
Closed --> [*]
@enduml
```

初始化示例：

```json
{
  "jsonrpc": "2.0",
  "id": "h-1",
  "method": "plugin.initialize",
  "params": {
    "pluginID": "com.example.text-tools",
    "sessionID": "session-a",
    "protocolVersions": [1],
    "hostAPI": "1.0.0",
    "requiredFeatures": ["typedCommands"],
    "optionalFeatures": ["streamAppend"],
    "limits": {
      "maxFrameBytes": 1048576,
      "maxChunkBytes": 262144,
      "maxResourceReadsInFlight": 4,
      "maxRequestsInFlight": 32
    }
  }
}
```

```json
{
  "jsonrpc": "2.0",
  "id": "h-1",
  "result": {
    "pluginID": "com.example.text-tools",
    "pluginVersion": "1.0.0",
    "protocolVersion": 1,
    "features": ["typedCommands"],
    "limits": {
      "maxFrameBytes": 1048576,
      "maxChunkBytes": 262144,
      "maxResourceReadsInFlight": 4,
      "maxRequestsInFlight": 32
    },
    "serviceContracts": []
  }
}
```

宿主将响应与已验证清单及实际启动进程交叉核对，不能仅凭插件自报身份授权。协商额度取双方支持的较小值；后续请求不得扩大。`requiredFeatures` 缺失则拒绝，未协商 `streamAppend` 则不能发送流式正文。

`plugin.activate` 参数为 `sessionID`、新的 `generation` 和已批准能力描述；返回该代次实际绑定的 `commandIDs`、`providerIDs`。返回集必须与清单和当前策略匹配，不接受临时新增入口。激活失败但清理成功回到 Ready；清理失败关闭进程。

## 8 方法目录与操作上下文

| 方法                         | 发起方向    | 类型  | 允许状态与返回                       |
| -------------------------- | ------- | --- | ----------------------------- |
| `plugin.initialize`        | 宿主 → 插件 | 请求  | Connected；协商结果                |
| `plugin.activate`          | 宿主 → 插件 | 请求  | Ready；代次与绑定清单                 |
| `plugin.deactivate`        | 宿主 → 插件 | 请求  | Activating 或 Active；清理结果与残留摘要 |
| `plugin.health`            | 宿主 → 插件 | 请求  | Ready 或 Active；健康快照           |
| `command.execute`          | 宿主 → 插件 | 请求  | Active；类型化结果或业务错误             |
| `service.invoke`           | 宿主 → 插件 | 请求  | Active；契约结果或业务错误              |
| `capability.request`       | 插件 → 宿主 | 请求  | Active 且操作存活；能力结果             |
| `task.cancel`              | 宿主 → 插件 | 请求  | 操作已知；取消确认，不代表终态               |
| `task.progress`            | 插件 → 宿主 | 通知  | 活跃操作；可合并进度                    |
| `stream.append`            | 插件 → 宿主 | 请求  | 已协商且流已授权；正文序号确认               |
| `resource.*`               | 插件 → 宿主 | 请求  | 句柄有效；数据或租约结果                  |
| `settings.snapshot/update` | 插件 → 宿主 | 请求  | Active；快照或写入版本                |

插件调用另一个插件的服务也使用 `capability.request`，以 `service.invoke` 能力和已声明依赖提交，内核创建子操作并路由；不允许插件直接连接其他插件进程。

业务请求示例：

```json
{
  "jsonrpc": "2.0",
  "id": "h-3",
  "method": "command.execute",
  "params": {
    "context": {
      "sessionID": "session-a",
      "generation": "gen-a",
      "operationID": "op-1",
      "remainingBudgetMs": 30000
    },
    "commandID": "com.example.text-tools.normalize",
    "input": {"text": " a  b ", "collapseSpaces": true}
  }
}
```

```json
{
  "jsonrpc": "2.0",
  "id": "h-3",
  "result": {
    "operationID": "op-1",
    "output": {"text": "a b", "changed": true},
    "streams": []
  }
}
```

初始化没有运行代次；生命周期控制使用会话与代次；业务及其能力、资源、流式请求必须携带完整操作上下文。健康请求不伪造业务操作。响应依据待响应映射验证，不依靠输出内容猜测所有者。

激活期间收到停用时先记录停止意图、取消激活任务，再统一清理；不得发布半套绑定。尚未提交的激活请求返回 cancelled，停用请求在清理完成后返回。Ready 状态对最近已停止代次的重复停用幂等返回已释放；其他代次不允许影响活跃实例。

业务预算耗尽后，取消、停用和资源释放仍可执行清理，但继续校验连接身份和资源归属，不恢复业务访问能力。响应允许乱序到达，由请求 ID 匹配；同一插件的生命周期转换和同一流的内容序号分别保持有序。

子调用的预算不大于父操作剩余值。接收端从收到请求时启动本地单调计时器，宿主原始计时器始终是最终上限；排队、协商和重试不得重置总预算。

### 8.1 方法参数与结果字段

| 方法                   | 参数中的业务字段                                                                                                | 成功 result 字段                                               |
| -------------------- | ------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------- |
| `plugin.activate`    | `sessionID`、`generation`、`grantedCapabilities`                                                          | `generation`、`commandIDs`、`providerIDs`                    |
| `plugin.deactivate`  | `sessionID`、`generation`、`reason`                                                                       | `generation`、`released`、`residuals`                        |
| `plugin.health`      | `sessionID`                                                                                             | `state`、可选 `generation`、`activeOperations`、`resourceCount` |
| `command.execute`    | `context`、`commandID`、`input`、可选 `streams`                                                              | `operationID`、`output`、`streams`、可选 `warnings`             |
| `service.invoke`     | `context`、`providerID`、`configurationID`、`contractID`、`contractVersion`、`methodID`、`input`、可选 `streams` | 与命令相同的结果封装                                                 |
| `capability.request` | `context`、`capabilityID`、`input`                                                                        | `operationID`、`output`                                     |
| `task.cancel`        | `context`、`reason`                                                                                      | `operationID`、`ack`                                        |
| `task.progress`      | `context`、可选 `fraction` 与 `message`                                                                     | 通知无响应；至少包含一个进度字段                                           |
| `settings.snapshot`  | `context`、`route`                                                                                       | `revision`、`values`                                        |
| `settings.update`    | `context`、`route`、`expectedRevision`、完整 `values`                                                        | 新的 `revision`                                              |

`fraction` 是 0 至 1 的有限数字，`message` 最长 256 个 Unicode 码点；未知总量时省略 fraction。清理结果 `released` 为布尔值，`residuals` 仅列资源种类与数量，非空时宿主不得重新使用该实例。配置写入为整份替换，版本冲突返回 `revisionConflict`，不静默覆盖。

命令与服务的请求 `streams` 是宿主已分配的 `{streamID, mediaType}` 数组，结果 `streams` 为 `{streamID, lastSeq}` 数组；普通调用使用空数组。`service.invoke` 的账户必须位于该 Provider 的授权配置范围内。跨服务代理请求由宿主重建调用者身份、代次与子操作上下文，不信任 input 中自报的身份字段。

## 9 取消与终态裁决

```plantuml
@startuml
participant 宿主任务 as H
participant 插件 as P
participant 外部服务 as R
H -> P : command.execute 或 service.invoke
P -> R : 发起业务请求
H -> P : task.cancel(op-1)
P --> H : accepted
note over H,P : accepted 只代表收到取消信号
alt 未发生副作用且已停止
  P --> H : 原请求返回 CANCELLED
else 远端成功已确认
  R --> P : 成功结果
  P --> H : 原请求返回成功
else 远端是否完成无法判断
  P --> H : 原请求返回 OUTCOME_UNKNOWN
end
@enduml
```

`task.cancel` 返回 `accepted`、`alreadyFinished` 或 `notFound`。取消请求有自己的 RPC ID，目标是 `operationID`；它不能替代或重复生成原请求的最终响应。

| 竞态或故障        | 终态               | 后续动作                    |
| ------------ | ---------------- | ----------------------- |
| 尚未派发即取消      | cancelled        | 不执行 Handler             |
| 纯计算已停止，结果未提交 | cancelled        | 丢弃未提交结果                 |
| 成功已提交后收到取消   | succeeded        | 返回 alreadyFinished，保留成功 |
| 副作用成功已确认     | succeeded        | 返回已确认结果，可附保存历史失败警告      |
| 上传已派发但连接丢失   | unknown          | 不自动重放，保留操作标识            |
| 纯计算进程退出      | failed           | 可由策略创建新的重试操作            |
| 期限到达且结果无法确定  | unknown 或 failed | 按副作用是否可能发生裁决，停止等待       |

每个操作由宿主原子提交一次终态。SDK 收到取消后检查取消点并释放资源，但最终裁决以已知副作用事实为准。宿主已经结束等待后，迟到结果进入诊断或显式对账，不覆盖 UI 终态。

一个会话内的唯一响应不等于远端副作用“恰好一次”。1.0 不自动重发断线前未确认的副作用请求；需要幂等键的服务必须在自身契约中明确定义。

## 10 流式输出与背压

本节消息示例属于已协商 `streamAppend` 的独立翻译会话，区别于第 7 节只启用命令的文本工具会话。

```plantuml
@startuml
participant Provider as P
participant 插件SDK as S
participant 宿主接收器 as H
participant 结果消费者 as C
P -> S : append(stream-1, 第1段)
S -> H : stream.append(seq=1)
H -> C : 有界交付第1段
C --> H : 接收完成
H --> S : ack(seq=1)
S --> P : append 完成
P -> S : append(stream-1, 第2段)
note over P,H : 同一流最多一个未确认正文块
P --> S : 结束业务并返回结果
S -> H : 原调用结果与 lastSeq
@enduml
```

```json
{
  "jsonrpc": "2.0",
  "id": "p-1",
  "method": "stream.append",
  "params": {
    "context": {
      "sessionID": "session-translation",
      "generation": "gen-translation",
      "operationID": "op-translate",
      "remainingBudgetMs": 45000
    },
    "streamID": "stream-1",
    "seq": 1,
    "text": "你好"
  }
}
```

| 项目  | 规则                                                           |
| --- | ------------------------------------------------------------ |
| 流创建 | 宿主为流式调用分配 `streamID` 并随调用授权，插件不能自行声明任意流                      |
| 顺序  | `seq` 从 1 连续递增；单块正文最多 32 KiB UTF-8                           |
| 确认  | 接收成功返回 `operationID`、`streamID`、`ackSeq`；确认表示交付有界消费者，不是磁盘持久化 |
| 背压  | 每流一个未确认块；消费者不读取则等待，受操作期限和取消约束                                |
| 去重  | 仅允许重试最近确认的片段：同序号同摘要只确认、不重复追加；旧片段、异内容或跳号报错                    |
| 完成  | 原调用结果列出每个流的 `lastSeq`；所有正文确认后才能提交成功                          |
| 中断  | 保留已收到部分内容并显示未完成；不得伪装完整译文                                     |
| 进度  | `task.progress` 每操作最多 20 次每秒，可合并或丢弃旧进度值                      |

流式正文不能放入无确认通知，也不能因 UI 刷新合并而丢失内容。SDK 可合并连续小片段为一块，但不得改变内容或顺序。

## 11 资源句柄与文件传输

```plantuml
@startuml
start
:宿主授权已有输入或创建写入资源;
:返回绑定操作与代次的租约;
if (写入资源？) then (是)
  :按偏移顺序写入并逐块确认;
  :seal 校验总长度与 SHA-256;
else (否)
  :按偏移有界读取并校验块摘要;
endif
:需要输出时转交新租约;
:操作结束释放借用与临时资源;
stop
@enduml
```

| 字段                     | 含义                                    |
| ---------------------- | ------------------------------------- |
| `resourceID`、`leaseID` | 数据对象和该持有者的租约；二者不互换                    |
| `owner`                | 消费者作用域与用途；插件借用绑定会话、代次和操作，宿主结果可持有独立作用域 |
| `access`               | 只读或创建中的可写；输入数据不可原地修改                  |
| `byteLength`           | 总长度，非负安全整数；大于策略上限直接拒绝                 |
| `expiresInMs`          | 该次传输时剩余租约，不改变宿主单调时钟上限                 |
| `media`                | 媒体类型；图像附原始尺寸、方向、色彩与位深元信息              |

| 方法                 | 输入与输出                                  |
| ------------------ | -------------------------------------- |
| `resource.create`  | 用途、媒体类型、预计长度 → 可写租约；需额度与能力批准           |
| `resource.read`    | 租约、偏移、长度 → Base64 数据、实际长度、SHA-256、是否结束 |
| `resource.write`   | 租约、偏移、块数据和摘要 → 已提交偏移                   |
| `resource.seal`    | 租约、总长度、完整摘要 → 不可变只读资源                  |
| `resource.retain`  | 有效租约、用途、申请时长 → 经批准的新租约                 |
| `resource.release` | 租约 → 幂等释放确认                            |

读取每资源最多四块在途；写入每资源最多一块在途且偏移必须连续。相同偏移与相同摘要的重试只确认已写内容，异内容拒绝，不覆盖。每块原始数据最多 256 KiB，整体额度在创建前预留。

输出资源先 seal，再由宿主为接收者分配输出租约，最后释放生产者借用。输出租约绑定接收者的结果作用域，不沿用生产者即将结束的操作作用域；`retain` 只延长自身获准持有范围，不能自行改写 owner。不能先结束操作再尝试导出已经失效的句柄。插件崩溃后回收其租约，不误删其他持有者仍使用的不可变数据。

## 12 错误模型

以下为另一个复制命令因能力未授权而失败的响应示例：

```json
{
  "jsonrpc": "2.0",
  "id": "h-9",
  "error": {
    "code": 1002,
    "message": "所需能力未获授权",
    "data": {
      "kind": "permissionDenied",
      "operationID": "op-copy",
      "outcome": "none",
      "retry": "afterUserAction",
      "details": {"capability": "clipboard.write"}
    }
  }
}
```

| 类别                    | RPC code                           | SDK kind 与行为                               |
| --------------------- | ---------------------------------- | ------------------------------------------ |
| 非法 JSON、请求、方法、参数、内部错误 | -32700、-32600、-32601、-32602、-32603 | 使用 JSON-RPC 标准含义                           |
| 状态与代次                 | 1001、1009                          | `invalidState`、`staleGeneration`；不执行业务     |
| 权限与依赖                 | 1002、1003                          | `permissionDenied`、`dependencyUnavailable` |
| 取消与期限                 | 1004、1005                          | `cancelled`、`deadlineExceeded`             |
| 资源与额度                 | 1006、1007                          | `resourceExpired`、`quotaExceeded`          |
| 副作用结果不明               | 1008                               | `outcomeUnknown`；禁止自动重试                    |
| 业务失败与版本冲突             | 1100、1101                          | `businessFailure`、`revisionConflict`       |

应用错误使用非保留的正整数代码；`details` 按错误 schema 校验。`outcome` 为 `none`、`committed` 或 `unknown`，表示副作用事实；`retry` 为 `never`、`safe` 或 `afterUserAction`，宿主可进一步收紧，不能只凭 Provider 声称 safe 就重放写操作。

已知成功但附带非致命问题，用成功 `result.warnings` 表达。消息不携带原始堆栈、文件私有路径、正文或密钥；诊断通过操作 ID 关联。

## 13 默认期限与隔离策略

| 项目    | 默认值与处理                               |
| ----- | ------------------------------------ |
| 初始化   | 5 秒，失败关闭连接                           |
| 激活    | 10 秒；失败清理，清理失败关闭进程                   |
| 停用    | 5 秒；超时撤销令牌并终止外部进程                    |
| 健康探测  | 2 秒，仅检查消息循环与状态，不发起网络业务               |
| 命令与服务 | 默认分别 30 秒、60 秒；显式长任务可申请，宿主总预算最多 1 小时 |
| 协议并发  | 每方向最多 32 个在途请求，其中至少 4 个槽位保留给控制请求     |
| 业务并发  | 以命令清单、Provider 限制与宿主额度的最小值为准         |
| 空闲进程  | 无活跃任务、服务和窗口租约后才可回收                   |

取消、停用、健康及维持结束所需的响应不能被正文队列饿死。正文发送等待确认时，接收循环仍必须服务控制请求；通知也受输出速率和字节额度约束。

纯计算断线后的重试创建新操作 ID，并记录关联；不可把新连接当成旧请求自然续传。代次更新使全部旧回调和旧能力失效，失效消息不重新激活插件。

## 14 兼容规则与合规测试

```plantuml
@startuml
left to right direction
artifact "SDK 类型与 schema" as Types
artifact "正反例消息夹具" as Fixtures
component 原生执行器 as Native
component 进程执行器 as Remote
component "合规测试器\n同一套行为断言" as Tests
Types --> Fixtures
Fixtures --> Tests
Tests --> Native
Tests --> Remote
@enduml
```

| 变更                  | 兼容处理                                  |
| ------------------- | ------------------------------------- |
| 新增可选控制字段或可选特性       | 忽略未使用字段；特性必须协商后使用                     |
| 新增命令或 Provider      | 新 ID 注册，不修改其他插件的契约                    |
| 必填字段、字段含义、单位或错误语义改变 | 提高相应契约主版本，拒绝不兼容调用                     |
| UI 新原语或系统新能力        | 宿主 API 升级并约束最低版本                      |
| SDK 实现重构            | 保持公开契约；原生插件随宿主重新构建，不承诺跨版本 Swift 二进制装载 |

| 合规夹具 | 必须验证                                |
| ---- | ----------------------------------- |
| 编解码  | Unicode 字节长度、半帧、多帧、重复头和键、非法长度、非对象消息 |
| 握手   | 身份、协议、必需特性、平台与契约不符时在执行代码前拒绝业务       |
| 注册   | 清单与绑定不符、重复 ID、部分激活失败均不能发布半套贡献       |
| 双向调用 | 等待能力回调期间仍能取消、接收响应和停止，无消息循环死锁        |
| 终态竞态 | 成功对取消、取消对期限、断线对远端完成逐一裁决且只提交一次       |
| 流式   | 连续序号、重复片段、跳号、慢消费者、取消、断流和 lastSeq 核对 |
| 资源   | 过期租约、跨操作越权、相同块重试、异内容冲突、seal 和输出租约转交 |
| 恢复   | 新连接不复用会话、代次、请求与资源；未知副作用不自动重放        |

Swift SDK 与其他语言 SDK 共用规范消息和行为向量。合规测试既检查正常响应，也检查错误、资源归还和失效后的不可调用；通过语法校验不等于通过运行时协议测试。

## 15 插件 MCP 模式（非宿主协议面）

本节描述 SDK 已提供的标准 MCP stdio 入口（`MacTool/ExtensionTransport/ProcessEntry/ExternalPluginMCP.swift`、`MacTool/ExtensionTransport/ProcessEntry/ExternalPluginMainModes.swift`），语义对齐 MCP `2024-11-05` 的 `initialize`/`ping`/`tools` 子集。插件只需声明工具与调用回调，分发与传输由 SDK 统一实现，不再逐插件手写 JSON-RPC 循环。该模式与第 6 节宿主 `Content-Length` 帧协议、第 7 节 `plugin.initialize` 握手是两条独立通道：同一插件进程同一时刻只选择一种 stdio 模式，MCP 模式不使用宿主帧、会话、代次与能力协商，本节也不改变第 6 至 14 节的帧格式、方法目录、错误代码与额度。MCP 客户端连的是插件自己的 stdio 入口，不是宿主的进程执行器。

stdout 是协议通道，只允许逐行输出 MCP 消息（每条一个 JSON 对象加换行）；日志、诊断与调试输出必须走 stderr，任何杂讯写入 stdout 都会污染消息流使客户端解析失败。`--print-manifest` 分支下 stdout 只允许清单字节，见本节末。

公开构成如下：

| 构成 | 契约 |
| --- | --- |
| `ExternalMCPTool` | 工具声明：`name`、`description`、`inputSchema`（`JSONValue`），在 `tools/list` 中原样透传给客户端 |
| `ExternalMCPToolHandler` | 调用回调类型 `@Sendable (name: String, arguments: JSONValue) async throws -> String`，返回文本结果 |
| `ExternalMCPToolError` | 结构化工具错误，`message` 原样成为 `isError` 文本结果 |
| `ExternalMCPDispatcher` | 纯分发器（无 IO）：输入单条 JSON-RPC 消息，输出应答 `JSONValue`，通知返回 `nil`，可独立单元测试；构造参数为 `serverName`、`serverVersion`、`defaultProtocolVersion`（缺省 `2024-11-05`）、`tools` 与 `handler` |
| `ExternalPluginMCP.run(dispatcher:input:output:)` | stdio 主循环：逐行读 stdin、顺序分发、逐行写 stdout，直到输入 EOF；`input`/`output` 缺省为标准输入/输出，测试可注入管道 |

方法分发与错误映射：

| 情形 | 处理 |
| --- | --- |
| `initialize` | 回显客户端 `params.protocolVersion`（字符串）；缺省或非字符串时回退 `defaultProtocolVersion`（默认 `2024-11-05`）；结果含 `capabilities.tools`（空对象）与 `serverInfo.name`/`.version`（取自分发器配置） |
| `ping` | 返回空对象结果 |
| `tools/list` | 按声明顺序输出工具的 `name`、`description`、`inputSchema` |
| `tools/call` | `params.name` 缺省为 `""`，`params.arguments` 缺省视为空对象；成功返回 `content: [{type: "text", text: <handler 返回文本>}]` |
| 工具 handler 抛错 | 不冒泡为协议错误，映射为结果 `content: [{type: "text", text: <错误文本>}]` 加 `isError: true`；文本依次取 `ExternalMCPToolError.message`、`LocalizedError.errorDescription`、错误描述字符串 |
| 未知方法（有 `id`） | 返回 JSON-RPC 错误，`code` 为 `-32601`，消息为「未找到方法：<方法名>」 |
| 通知或非对象消息（无 `id`） | 不回包，分发器返回 `nil` |
| 空行、非法 UTF-8 或无法解析的行 | 主循环跳过该行、不回包、不退出循环 |

线缆边界为 `ExternalPluginMCP.wireBounds`：单条消息最大 64 MiB（`64 * 1024 * 1024` 字节），最大深度 64、单字符串最长 16 MiB、容器元素最多 65536，使大文档往返不受严格 JSON 默认 1 MiB 限制；超界行解析失败，按上表跳过该行。第 6 节宿主帧的 1 MiB 正文上限不适用于本模式。

主循环顺序处理消息：每行完成分发与写出后才处理下一行，长耗时工具调用期间后续消息只是排队，客户端不得依赖并发处理或乱序响应。输入 EOF 时残余的无换行行同样处理一次之后退出；读取失败则直接返回。

父进程看门狗 `ExternalPluginMCP.startParentWatchdog(intervalSecs:onParentReplaced:)` 以给定间隔（缺省 5 秒）轮询父进程 ID，发现父进程已被替换时回调一次后停止轮询。回调内应做自身注销并退出，避免客户端整体退出后 MCP 进程成为孤儿常驻（消费示例 `Plugins/MarkReview/Runtime/MarkReviewMCP.swift` 在回调中调用 `Darwin.exit(0)`）。

插件 `main` 的公共模式助手在 `ExternalPluginMainModes`（`MacTool/ExtensionTransport/ProcessEntry/ExternalPluginMainModes.swift`）：

| 助手 | 契约 |
| --- | --- |
| `printManifestIfRequested(arguments:argument:makeManifest:write:)` | 参数含 `--print-manifest`（默认名，可改）时由清单构造器生成清单并一次性写入 stdout（缺省写真实 stdout）；三态返回 `PrintManifestOutcome`：`.notRequested` 正常继续启动、`.printed` 已输出、`.failed` 构造失败且不输出；助手不擅自退出进程，调用方按既有约定在 `.failed` 时以退出码 `2` 结束 |
| `ignoreSIGPIPE()` | 忽略 SIGPIPE，使管道对端异常关闭时由写入方处理错误而不是被信号直接终止进程；宿主协议与 MCP 两种 stdio 模式共用 |

接入示例（工具声明、分发顺序与输出纪律）见 [插件开发者指南](plugin-developer-guide.md) 第 3.4 节。
