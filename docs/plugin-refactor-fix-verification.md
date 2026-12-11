> 本报告记录前一阶段的内嵌适配器修复。原有功能现已进一步拆为独立进程安装包，最新结果见 [原生功能插件](native-feature-plugins.md)。

# 插件化重构 CR 修复与验证

日期：2026-12-11。审查基线：6e1cc86；修复保留在当前工作区。

## 修复对应关系

| CR 项 | 修复 |
| --- | --- |
| 业务尚未接入插件生命周期 | 内置功能经 HostedFeaturePlugin 接入原生工厂，准备只执行一次，启动、停用及再次启用由宿主管理；保留现有 UI/Controller 作为兼容适配层。业务领域代码拆至 FeaturePlugins，Provider 实现拆至 ProviderPlugins，两个库只依赖 PluginSDK。 |
| 菜单命令恒失败 | 生产激活器接入原生和外部命令路由，增加 JSON 参数、真实结果、预算及取消传递；外部插件同时接入设置反向 RPC。 |
| 主线程退出屏障阻塞 | 使用 applicationShouldTerminate 的 terminateLater 与异步回复，增加幂等终止屏障，不再同步阻塞 MainActor。 |
| 管理页与宿主运行态分裂 | 管理动作统一经宿主启停，清单缓存命中也检查启用意图；启停加锁，维护期间拒绝新调用，菜单依据当前启用记录支持休眠激活。 |
| 更新在启动前提交 | 提交前实际激活及健康检查；失败回滚版本/记录并恢复原运行实例；内置插件随应用更新。 |
| 启动未恢复更新日志 | 宿主加载、激活前恢复持久化事务；恢复后目录注册接受一致的已恢复描述。 |
| 安装按钮无行为 | 选择目录、复制至私有暂存目录、完整性验证、明确的信任确认、安装事务及失败清理；拒绝外部进程内代码包。 |
| 工作流与服务未接线 | 工作流节点经统一命令入口传参及回传结果；按用户确认的节点命令集授权；接入带调用方、作用域和账户限制的服务注册表与外部服务桥，并注册本地翻译 Provider。 |

同时修复：管理 Presenter 改为可观察状态；卸载确认不在异步任务开始前被清空；设置 UI 与运行时共享存储，清除设置同时失效内存缓存；插件凭据使用独立 Keychain 命名空间。新增边界负例检测业务代码回流内核或业务库反向导入内核。

最后一轮全量回归发现并修复流中止通知顺序竞态：先发布所属操作的取消请求，再恢复等待错误确认的生产者，防止消费者失败已经返回而取消状态尚未发布。

## 验证结果

| 检查 | 结果 |
| --- | --- |
| 应用 MacToolCoreTests | 188 个通过，0 失败；包含 13 个新增生产接线测试 |
| 独立 MacToolPlatformTests | 1047 个通过，0 失败；包含新增的设置清除隔离测试 |
| 流消费者失败取消用例 | 连续 30 轮通过 |
| Release 构建 | arm64、x86_64 构建通过；未执行分发签名 |
| 模块边界 | 源码、project.yml、生成工程检查通过；自检 7 个正例、14 个负例通过 |
| 工作区空白检查 | git diff --check 通过 |

生产接线测试覆盖原生命令参数/结果、停用后拒绝缓存命令、重复启停与准备一次、管理页激活后的退出清理、异步退出回复、账户隔离、更新启动失败回滚、启动恢复日志、安装信任取消、实际声明式工作流执行及未授权节点拒绝。真实独立子进程用例经生产适配器完成握手、激活、反向设置读取、文本命令与停用，不以假会话代替。

主要命令：

```sh
xcodegen generate
xcodebuild -project MacTool.xcodeproj -scheme MacTool -configuration Debug -destination 'platform=macOS,arch=arm64' CODE_SIGNING_ALLOWED=NO -only-testing:MacToolCoreTests test
xcodebuild -project MacTool.xcodeproj -scheme PluginPlatform -configuration Debug CODE_SIGNING_ALLOWED=NO test
xcodebuild -project MacTool.xcodeproj -scheme PluginPlatform -configuration Debug CODE_SIGNING_ALLOWED=NO -only-testing:MacToolPlatformTests/StreamingBackpressureTests/testConsumerFailureAbortsStreamAndRequestsOperationCancellation -test-iterations 30 test
xcodebuild -project MacTool.xcodeproj -scheme MacTool -configuration Release CODE_SIGNING_ALLOWED=NO build
bash Scripts/check-module-boundaries.sh --self-test
git diff --check
```

实际执行各命令使用独立的 /tmp/mactool-cr-* derivedDataPath。日志与 xcresult 位置可从下列日志取得：

- /tmp/mactool-cr-core-tests-complete.log
- /tmp/mactool-cr-app-tests-final.log
- /tmp/mactool-cr-platform-verified.log
- /tmp/mactool-cr-stream-race.log
- /tmp/mactool-cr-release-verified.log
- /tmp/mactool-cr-boundaries-final.log

首轮并发构建期间，应用图像绘制的两条 16 ms 性能断言失败；串行完整复跑全部通过，未放宽性能阈值。

## 未计为通过的项目

- XCTest UI Runner 在无签名和本地签名两次尝试中均停留于启动阶段，未进入选定的菜单、设置和截图用例；已终止本次挂起的 Runner。不能据此宣称 UI 冒烟通过。对应日志：/tmp/mactool-cr-ui-tests.log、/tmp/mactool-cr-ui-signed.log。
- 当前环境没有 SwiftLint / SwiftFormat 可执行文件，未宣称这两项检查通过。
- 未进行真实 TCC、远程 Provider 账户、真实凭据写入/清除及发布者签名验收。既有发布者验签器仍未配置，开发包安装会明确请求信任确认；这些结果不等同于完整发布验收。
