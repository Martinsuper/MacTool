# MacTool Extension Host (Node.js shared runtime)

单共享 Node.js Extension Host：宿主懒启动 1 个常驻子进程，通过 stdin/stdout 的
`Content-Length: <bytes>\r\n\r\n<UTF-8 JSON>` 帧传输 JSON-RPC 2.0（单帧上限 1 MiB，
长度恒为 `Buffer.byteLength(payload, "utf8")`）。stdout 专用于协议帧，一切诊断写 stderr。

## 构建与运行

```sh
npm install
npm run build        # esbuild -> dist/host.mjs（单文件 bundle）
npx tsc --noEmit     # 严格模式类型检查
npm test             # node --test（test/*.test.mjs）
node dist/host.mjs   # 直接运行（等待宿主帧）
```

Node ≥ 20，ESM。

## 协议（host → ext host）

`extHost.initialize`、`extHost.plugin.load/activate/deactivate/reload/health`、
`extHost.command.execute`、`extHost.service.invoke`、`extHost.ui.event`、
`extHost.task.cancel`，另支持通知/请求 `rpc.cancel`、`$/cancelRequest`。
ext host → host 入站：`extHost.inbound.capability`（`{pluginToken, request: CapabilityRequestParams}`）、
`extHost.inbound.settingsSnapshot` / `settingsUpdate`、`extHost.inbound.uiUpdate`。

保留错误码：`invalidState=1001`、`permissionDenied=1002`、`dependencyUnavailable=1003`、
`cancelled=1004`、`deadlineExceeded=1005`、`resourceExpired=1006`、`quotaExceeded=1007`、
`outcomeUnknown=1008`、`staleGeneration=1009`、`businessFailure=1100`、`revisionConflict=1101`，
错误 `data` 为 `{kind, operationID?, outcome, retry, details?}`。

## 插件模块契约（运行时接受的形状）

`load` 以 `import(pathToFileURL(entryPath).href + '?v=' + generation)` 动态导入
（entryPath 相对 `packageDir` 解析），`reload` 同理并先失活旧代次。模块可为：

- 默认导出对象 `{ commands, services, mcpTools, activate, deactivate, onUIEvent }`；
- 具名导出 `activate/deactivate/commands/...`；
- 工厂函数（默认导出或 `createPlugin`），在 load 时以 scoped api 调用一次，
  其返回对象即插件对象；工厂无返回值时该函数本身视为 `activate`。

`commands` 可为 `Record<commandID, handler>`、`Map`、或 `{id, handler}[]`；
handler 也可为 `{execute|run|handle|invoke}` 对象。`services` 可为
`Record<providerID, handler | {methods: Record<methodID, handler>} | Record<methodID, handler>>`。

Handler 签名：`handler(input, ctx, api)`，`ctx` 含 `{signal, context, operationID, mactool/api, commandID|providerID+methodID, input}`；
返回值即命令输出（或完整 `InvocationResult` 形状），`undefined` 归一为 `null`。
`activate(api, ctx)` 可 `api.registerCommand(id, handler)` / `api.registerService(...)` /
`api.onUIEvent(handler)` 动态注册（返回 disposable，deactivate 时自动撤销）；
`deactivate(reason, ctx)` 在停用/重载/关机时调用。

## Scoped `mactool` API（按 pluginToken + 操作上下文绑定）

- `api.capability.request(id, input)`（亦可调用形态 `api.capability(id, input)`、`call/invoke` 别名）
  → `extHost.inbound.capability`，返回宿主结果的 `output`；`requestResult` 返回完整信封。
- `api.settings.snapshot(route?)` / `api.settings.update(route, values, expectedRevision)`
  （亦支持 `update(values, expectedRevision)` 与单对象参数）→ settings 入站方法。
- `api.ui.update(viewSessionID, view)` / `api.ui.render(view)` → `extHost.inbound.uiUpdate`。
- `api.pluginID`、`api.generation`、`api.pluginToken`、`api.grantedCapabilities`、
  `api.packageDir`、`api.dataDir`、`api.webviewRoot`、`api.signal`、`api.log(...)`（写 stderr）。

单插件命令/activate 抛错及模块内 `unhandledRejection` 被隔离为错误响应/日志，
Host 继续服务其它插件。SIGINT/SIGTERM/stdin EOF 时有序 deactivate 全部活跃插件后退出（码 0）。
