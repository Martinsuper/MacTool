import AppKit
import PluginSDK

@MainActor
final class MacToolAppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
  static private(set) var shared: MacToolAppDelegate?
  private var statusItem: NSStatusItem?
  /// 常驻挂载的状态菜单：系统负责弹出与 tracking，内容在 menuNeedsUpdate 时重建。
  private let statusMenu = NSMenu(title: "MacTool")
  private var platform: ProductionPluginPlatform?
  private var menuBuilder: PluginMenuBuilder?
  private var activationObserver: NSObjectProtocol?
  private var titleSlotConfigObserver: NSObjectProtocol?
  /// 标题槽刷新循环任务（每 30 秒拉一次占用插件的 manage 状态；配置变更时重启）。
  private var titleSlotTask: Task<Void, Never>?
  /// 圆环当前展示比例（扫过动画起点）；nil 表示当前为默认品牌图标。
  private var displayedRingFraction: Double?
  /// 多圆环当前展示层值（每项一枚圆环的外→内层比例，仅现存层）；动画起点。
  private var displayedRings: [[Double]] = []
  /// 标题槽最近一次成功拉取的描述快照（宿主下拉明细复用同一份缓存，不重复请求）。
  private var titleSlotCachedDescriptor: (pluginID: PluginID, descriptor: PluginManagementDescriptor)?
  private var ringAnimationTask: Task<Void, Never>?
  /// ⌥Space 命令面板全局热键监视器（仅真实启动副作用模式注册；退出时移除）。
  private var commandPaletteHotkeyMonitors: [Any] = []
  private let terminationBarrier = PluginTerminationBarrier()

  func applicationDidFinishLaunching(_ notification: Notification) {
    if HostAppRuntime.shouldRunAppStartupSideEffects, HostSingleInstanceGuard.activateExistingInstanceIfNeeded() {
      NSApp.terminate(nil)
      return
    }
    Self.shared = self
    NSApp.setActivationPolicy(.accessory)
    ensureStatusItemVisibleInMenuBar()
    statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    // 显式 autosave 名与旧版单体应用的自动名（Item-0，其 Visible 持久值
    // 可能为 0）脱钩：新名下无历史记录，默认可见；此后显隐由宿主设置
    // （StatusMenuCustomization.showStatusItem）决定并持久化。旧遗留键
    // feature.menuBar.enabled / hideStatusItem 不参与解析（写入它们的是
    // 已移除的代码路径，遵循会让图标永久消失）。
    statusItem?.autosaveName = "MacToolStatusItem"
    statusItem?.button?.image = makeDefaultStatusImage()
    statusItem?.button?.toolTip = "MacTool 插件宿主"
    // 菜单常驻挂载、由系统弹出：内容在 menuNeedsUpdate 里每次打开前重建。
    // 不可用按钮 action 里临时挂菜单 + performClick 打开——macOS 27 上
    // MenuBarAgent 以合成 mouseUp 触发 action，真实 mouseUp 随后落入
    // performClick 的 tracking 并取消刚打开的菜单（闪退的老 bug）。
    statusMenu.delegate = self
    statusItem?.menu = statusMenu
    statusItem?.button?.setAccessibilityIdentifier("mactool-status-button")
    let showsStatusItem = StatusMenuCustomizationStore().load().showsStatusItem
    statusItem?.isVisible = showsStatusItem
    // 启动诊断一行（无凭据/用户数据）：解析后图标生效值、创建结果与旧键在场情况。
    NSLog(
      "MacTool host: statusItem created=%@ visible=%@ image=%@ legacyFeatureMenuBarEnabled=%@ legacyHideStatusItem=%@",
      "true", String(statusItem?.isVisible ?? false), String(statusItem?.button?.image != nil),
      String(UserDefaults.standard.object(forKey: "feature.menuBar.enabled") != nil),
      String(UserDefaults.standard.object(forKey: "hideStatusItem") != nil)
    )
    if HostAppRuntime.shouldRunAppStartupSideEffects {
      platform = ProductionPluginPlatform.makeIfAvailable()
      if let platform {
        menuBuilder = PluginMenuBuilder(
          host: platform.host, catalog: platform.catalog, managementStore: platform.managementStore,
          openPluginSettings: { [weak self] pluginID in
            guard let self, let platform = self.platform else { return }
            HostSettingsPageWindow.present(platform: platform, selectedPluginID: pluginID)
          },
          statusDetailProvider: { [weak self] pluginID in
            guard let self, let cached = self.titleSlotCachedDescriptor, cached.pluginID == pluginID else { return nil }
            return cached.descriptor
          }
        )
        // status-bar.update 能力回流：标题字段直接刷新菜单栏标题槽。
        platform.extensionHostComposition.statusBarUpdateHandler = { [weak self] input in
          self?.applyStatusBarUpdate(input)
        }
        installCommandPaletteHotkeyIfNeeded()
        Task {
          _ = await platform.host.bootstrap()
          _ = await menuBuilder?.refreshActivatedPluginIDs()
          platform.extensionHostComposition.refreshCommandPalette()
          platform.extensionHostComposition.startRuntimeServicesIfNeeded()
          self.restartTitleSlotRefresh()
        }
      }
    }
    // 系统外观切换（浅/深）时立即重拉重绘：轨道/文字颜色为绘制时快照，迟到一拍会糊一分钟。
    // 经隐形视图的 viewDidChangeEffectiveAppearance 回调（官方推荐路径，KVO 不可靠）。
    installTitleSlotAppearanceWatcher()
    // 标题槽配置变更（设置页写入后进程内通知）：立即按新配置刷新并重启 60 秒循环。
    titleSlotConfigObserver = NotificationCenter.default.addObserver(
      forName: .macToolStatusBarTitleConfigChanged, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.restartTitleSlotRefresh() }
    }
    activationObserver = DistributedNotificationCenter.default().addObserver(
      forName: .macToolHostActivateExistingInstance, object: nil, queue: .main
    ) { [weak self] notification in
      // Notification 非 Sendable：先在回调内提取 Sendable 字符串，再进 MainActor 区域。
      let action = notification.userInfo?["mactoolHostAction"] as? String
      let rawPluginID = notification.userInfo?["mactoolHostPluginID"] as? String
      let rawPage = notification.userInfo?["mactoolHostPage"] as? String
      MainActor.assumeIsolated {
        guard let self, let platform = self.platform else { return }
        // 二次启动可携带页面意图：--show-settings 开设置页，其余开插件管理页。
        if action == "settings" {
            // 宿主固定页直达（如截图缺屏幕录制权限时请求「权限与系统」）。
            if rawPage == "permissions" {
                HostSettingsPageWindow.present(platform: platform, selection: .permissions)
            } else if let rawPluginID,
               let pluginID = try? PluginID(rawPluginID),
               platform.catalog.manifest(for: pluginID) != nil {
                // 插件进程可附带 mactoolHostPluginID 请求直达其设置 tab（启动器“管理
                // 应用…”/截图“打开截图设置”在用）；ID 无效或插件不在目录中时回落默认设置页。
                HostSettingsPageWindow.present(platform: platform, selectedPluginID: pluginID)
            } else {
                self.openSettings()
            }
        } else {
            self.openManagement()
        }
      }
    }
    // UI 测试缝：以隔离临时平台直接呈现宿主统一设置页（见 HostSettingsPageWindow）。
    // 与 --show-settings 同口径延至下一 runloop（启动阶段同步开窗不生效）。
    if CommandLine.arguments.contains("--ui-test-open-host-settings") {
      DispatchQueue.main.async { HostSettingsPageWindow.presentUITestFixture() }
    }
    // 两参数同传时管理页优先，与二次启动转发口径（activationAction）一致，只开一个窗口。
    else if CommandLine.arguments.contains("--show-plugin-management") {
      DispatchQueue.main.async { self.openManagement() }
    } else if CommandLine.arguments.contains("--show-settings") {
      DispatchQueue.main.async { self.openSettings() }
    }
  }

  func buildMenu() -> NSMenu {
    let menu = NSMenu(title: "MacTool")
    for item in makeMenuItems() { menu.addItem(item) }
    return menu
  }

  /// 状态菜单条目（每次打开前经 menuNeedsUpdate 重建，保证插件增减即时反映）。
  private func makeMenuItems() -> [NSMenuItem] {
    var items = menuBuilder?.makeItems() ?? []
    if !items.isEmpty { items.append(.separator()) }
    // 「命令面板…」打开统一命令面板（⌥Space；平台未装配时禁用）。
    let paletteItem = NSMenuItem(title: "命令面板…", action: #selector(showCommandPalette), keyEquivalent: " ")
    paletteItem.keyEquivalentModifierMask = [.option]
    paletteItem.isEnabled = platform != nil
    paletteItem.target = self
    items.append(paletteItem)
    // 「设置…」打开宿主统一设置页（聚合各插件设置贡献与设置命令入口，
    // 插件管理为其中一个 tab，不再单列菜单项）。
    for (title, action) in [("设置…", #selector(openSettings)), ("退出 MacTool", #selector(quit))] {
      let keyEquivalent = title == "退出 MacTool" ? "q" : (title == "设置…" ? "," : "")
      let item = NSMenuItem(title: title, action: action, keyEquivalent: keyEquivalent)
      // 平台未装配（降级启动/测试）时设置页无页面可开，直接禁用避免点了无反应。
      if action == #selector(openSettings) {
        item.isEnabled = platform != nil
      }
      item.target = self
      items.append(item)
    }
    return items
  }

  func menuNeedsUpdate(_ menu: NSMenu) {
    guard menu === statusMenu else { return }
    menu.removeAllItems()
    for item in makeMenuItems() { menu.addItem(item) }
  }

  // MARK: - 状态栏标题槽

  private var appearanceWatcherWindow: NSWindow?

  /// 安装外观监听隐形视图：置于 1x1 隐形窗中，外观切换时 viewDidChangeEffectiveAppearance
  /// 回调触发标题槽重拉重绘（轨道/文字在新外观下重新取色，立即生效）。
  private func installTitleSlotAppearanceWatcher() {
    let watcher = TitleSlotAppearanceWatcherView()
    watcher.onEffectiveAppearanceChange = { [weak self] in
      guard let self else { return }
      Task { @MainActor [weak self] in await self?.performTitleSlotRefresh() }
    }
    let window = NSWindow(
      contentRect: NSRect(x: -100, y: -100, width: 1, height: 1),
      styleMask: [.borderless], backing: .buffered, defer: false
    )
    window.contentView = watcher
    window.isOpaque = false
    window.backgroundColor = .clear
    window.alphaValue = 0
    window.ignoresMouseEvents = true
    window.hasShadow = false
    window.isReleasedWhenClosed = false
    window.orderFrontRegardless()
    appearanceWatcherWindow = window
  }

  /// （重）启动标题槽刷新循环：配置未选插件时清空标题并停循环；选中时立即刷新
  /// 一次，此后每 60 秒经该插件的 manage 命令拉状态行刷标题。仅当插件有启用
  /// 意图才拉取（管理存储口径），已停用插件不会被轮询唤醒、标题随之清空。
  private func restartTitleSlotRefresh() {
    titleSlotTask?.cancel()
    titleSlotTask = nil
    guard platform != nil,
          let rawPluginID = StatusMenuCustomizationStore().load().titleSlotPluginID,
          !rawPluginID.isEmpty else {
      applyTitleSlot(text: "", fraction: nil, rings: [])
      return
    }
    titleSlotTask = Task { [weak self] in
      while !Task.isCancelled {
        await self?.performTitleSlotRefresh()
        try? await Task.sleep(nanoseconds: 30_000_000_000)
      }
    }
  }

  /// 拉一次标题槽状态：占用插件 → manage describe → 指定状态行值（截断防拉宽菜单栏）。
  private func performTitleSlotRefresh() async {
    guard let platform else { return }
    let config = StatusMenuCustomizationStore().load()
    guard let rawPluginID = config.titleSlotPluginID,
          let pluginID = try? PluginID(rawPluginID) else {
      applyTitleSlot(text: "", fraction: nil, rings: [])
      return
    }
    let isEnabled = (try? platform.managementStore.allRecords())?
      .contains { $0.pluginID == pluginID && $0.enabledIntent } ?? false
    guard isEnabled,
          let commandID = platform.catalog.manifest(for: pluginID)?.contributions.commands
            .first(where: { $0.id.rawValue == pluginID.rawValue + ".manage" })?.id else {
      applyTitleSlot(text: "", fraction: nil, rings: [])
      return
    }
    do {
      let output = try await platform.host.invokeCommand(
        commandID: commandID,
        input: PluginManagementRequest.describe().jsonValue,
        options: CallOptions(requestedTotalBudgetMs: 10_000)
      )
      guard PluginManagementDescriptor.failureMessage(in: output) == nil else {
        applyTitleSlot(text: "", fraction: nil, rings: [])
        return
      }
      let descriptor = PluginManagementDescriptor(json: output)
      titleSlotCachedDescriptor = (pluginID, descriptor)
      let row = config.titleSlotStatusKey.flatMap { key in
        descriptor.status.first { $0.key == key }
      } ?? descriptor.status.first
      // 多圆环组：描述中携带 fractions 的前三行（现存层并排），与所选文本行独立；
      // 每行 iconLabel 与圆环同序透传（贴身样式画环前方短标签）。
      let ringRows = Array(
        descriptor.status.filter { ($0.fractions ?? []).contains(where: { $0 >= 0 }) }.prefix(3)
      )
      applyTitleSlot(
        text: row?.value ?? "",
        fraction: row?.fraction ?? row?.fractions?.filter { $0 >= 0 }.min(),
        rings: ringRows.compactMap { $0.fractions },
        labels: ringRows.map { $0.iconLabel }
      )
    } catch {
      applyTitleSlot(text: "", fraction: nil, rings: [])
    }
  }

  /// 按样式应用标题槽呈现：仅文字（默认图标+文本）/ 仅圆环 / 圆环+文字 /
  /// 多圆环+文字（rings 为并排多枚嵌套层圆环，取描述带 fractions 的前三行）；
  /// 行无数值时图形样式回退默认品牌图标（行为同仅文字）。
  private func applyTitleSlot(text: String, fraction: Double?, rings: [[Double]], labels: [String?] = []) {
    switch StatusMenuCustomizationStore().load().titleSlotStyleValue {
    case .textOnly:
      restoreDefaultStatusImage()
      setStatusTitle(text)
    case .ringOnly:
      setRingImage(fraction: fraction)
      setStatusTitle("")
    case .ringWithText:
      setRingImage(fraction: fraction)
      setStatusTitle(text)
    case .multiRingWithText:
      setMultiRingImage(rings: rings, labels: labels)
      setStatusTitle(text)
    case .multiRingWithPercents:
      // 贴身数字：每环前方短标签、右侧紧贴最紧层百分比（同画进合成图），不另加标题文本。
      let percents = rings.map { ring in
        Int(((ring.filter { $0 >= 0 }.min() ?? 0) * 100).rounded())
      }
      setMultiRingImage(rings: rings, percents: percents, labels: labels)
      setStatusTitle("")
    }
    // 空呈现（无配置/未启用/拉取失败）即失效下拉明细缓存。
    if text.isEmpty, fraction == nil, rings.isEmpty {
      titleSlotCachedDescriptor = nil
    }
  }

  /// 菜单栏默认图标：全彩品牌图（与应用图标同一渲染源），非模板以保留蓝色；
  /// 原图 256px 缩放到菜单栏尺寸。品牌图缺失时回落为品牌内的堆叠符号。
  private func makeDefaultStatusImage() -> NSImage? {
    if let named = NSImage(named: "MacToolBrand") {
      let image = NSImage(size: NSSize(width: 18, height: 18))
      image.addRepresentations(named.representations)
      image.isTemplate = false
      return image
    }
    let fallback = NSImage(systemSymbolName: "square.stack.3d.up", accessibilityDescription: "MacTool")
    fallback?.isTemplate = true
    return fallback
  }

  private func restoreDefaultStatusImage() {
    ringAnimationTask?.cancel()
    ringAnimationTask = nil
    displayedRingFraction = nil
    displayedRings = []
    statusItem?.button?.image = makeDefaultStatusImage()
  }

  /// 单圆环设值：比例无变化直接定帧；变化时 0.6 秒扫过动画（20 步 × 30ms，缓出）。
  private func setRingImage(fraction: Double?) {
    ringAnimationTask?.cancel()
    ringAnimationTask = nil
    guard let fraction else {
      restoreDefaultStatusImage()
      return
    }
    let from = displayedRingFraction ?? 0
    guard abs(from - fraction) > 0.001 else {
      statusItem?.button?.image = StatusBarRingRenderer.image(fraction: fraction)
      displayedRingFraction = fraction
      displayedRings = [[fraction]]
      return
    }
    ringAnimationTask = Task { @MainActor [weak self] in
      let steps = 20
      for step in 1...steps {
        if Task.isCancelled { return }
        let t = Double(step) / Double(steps)
        let eased = 1 - pow(1 - t, 3)
        let value = from + (fraction - from) * eased
        self?.statusItem?.button?.image = StatusBarRingRenderer.image(fraction: value)
        self?.displayedRingFraction = value
        self?.displayedRings = [[value]]
        try? await Task.sleep(nanoseconds: 30_000_000)
      }
    }
  }

  /// 多圆环设值：按环/层逐项插值扫过（缺失侧按 0 起扫/收尾），无变化直接定帧。
  /// percents 为每环贴身数字（动画期显示目标值，弧在其下扫过）。
  private func setMultiRingImage(rings: [[Double]], percents: [Int]? = nil, labels: [String?]? = nil) {
    // 保留层序号与 -1 哨兵（缺层不移位），仅剔除整环皆缺的项。
    let target = rings.filter { $0.contains(where: { $0 >= 0 }) }
    guard !target.isEmpty else {
      restoreDefaultStatusImage()
      return
    }
    let from = displayedRings
    let unchanged = from.count == target.count && zip(from, target).allSatisfy { pair in
      pair.0.count == pair.1.count && zip(pair.0, pair.1).allSatisfy { abs($0 - $1) <= 0.001 }
    }
    guard !unchanged else {
      statusItem?.button?.image = StatusBarRingRenderer.compositeImage(rings: target, percents: percents, labels: labels)
      displayedRings = target
      displayedRingFraction = target.first?.filter { $0 >= 0 }.min()
      return
    }
    ringAnimationTask?.cancel()
    ringAnimationTask = Task { @MainActor [weak self] in
      let steps = 20
      for step in 1...steps {
        if Task.isCancelled { return }
        let t = Double(step) / Double(steps)
        let eased = 1 - pow(1 - t, 3)
        let frame = Self.interpolatedRings(from: from, to: target, eased: eased)
        self?.statusItem?.button?.image = StatusBarRingRenderer.compositeImage(rings: frame, percents: percents, labels: labels)
        self?.displayedRings = frame
        self?.displayedRingFraction = frame.first?.filter { $0 >= 0 }.min()
        try? await Task.sleep(nanoseconds: 30_000_000)
      }
      // 收尾定帧：精确目标层（含消失层的撤除与整环增减）。
      self?.statusItem?.button?.image = StatusBarRingRenderer.compositeImage(rings: target, percents: percents, labels: labels)
      self?.displayedRings = target
    }
  }

  /// 多圆环插值：逐环逐层线性补间；两侧皆缺的层保持 -1 哨兵（渲染跳过），
  /// 一侧缺失按 0 起扫/收尾。
  private static func interpolatedRings(from: [[Double]], to: [[Double]], eased: Double) -> [[Double]] {
    let ringCount = max(from.count, to.count)
    return (0..<ringCount).map { index in
      let fromLayers = index < from.count ? from[index] : []
      let toLayers = index < to.count ? to[index] : []
      let layerCount = max(fromLayers.count, toLayers.count)
      return (0..<layerCount).map { layer in
        let startRaw = layer < fromLayers.count ? fromLayers[layer] : -1
        let endRaw = layer < toLayers.count ? toLayers[layer] : -1
        if startRaw < 0, endRaw < 0 { return -1.0 }
        let start = max(startRaw, 0)
        let end = max(endRaw, 0)
        return start + (end - start) * eased
      }
    }
  }

  /// 刷新状态项标题（超长截断为 42 字加省略号，避免把菜单栏拉宽）。
  private func setStatusTitle(_ text: String) {
    let trimmed = text.count > 42 ? String(text.prefix(42)) + "…" : text
    statusItem?.button?.title = trimmed
  }

  /// Tahoe（macOS 26+）下新建 status item 若无可见性记录，默认收入控制中心
  /// 溢出区而非主菜单栏（表现为图标找不到）。可见性双键存放在
  /// com.apple.controlcenter 域：`NSStatusItem Visible <autosaveName>` 与
  /// `NSStatusItem VisibleCC <autosaveName>`。autosave 名取无点号形式
  /// （带点名在 Tahoe 下未登记成功）。仅当键缺失且宿主设置允许显示时写入
  /// true——用户此后的拖放/隐藏由系统维护这些键，启动不再覆盖；设置页
  /// 开关走 isVisible 并同步写入同域双键。
  private func ensureStatusItemVisibleInMenuBar() {
    guard StatusMenuCustomizationStore().load().showsStatusItem else { return }
    let visibleKey = "NSStatusItem Visible MacToolStatusItem"
    let controlCenterDefaults = UserDefaults(suiteName: "com.apple.controlcenter")
    guard controlCenterDefaults?.object(forKey: visibleKey) == nil else { return }
    controlCenterDefaults?.set(true, forKey: visibleKey)
    controlCenterDefaults?.set(true, forKey: "NSStatusItem VisibleCC MacToolStatusItem")
    controlCenterDefaults?.synchronize()
  }

  /// 设置页「在菜单栏显示图标」开关的实时应用（持久化由设置页经
  /// StatusMenuCustomizationStore 完成，本方法额外同步系统可见性双键）。
  func setStatusItemVisible(_ visible: Bool) {
    statusItem?.isVisible = visible
    let controlCenterDefaults = UserDefaults(suiteName: "com.apple.controlcenter")
    controlCenterDefaults?.set(visible, forKey: "NSStatusItem Visible MacToolStatusItem")
    controlCenterDefaults?.set(visible, forKey: "NSStatusItem VisibleCC MacToolStatusItem")
    controlCenterDefaults?.synchronize()
  }

  @objc private func openManagement() {
    guard let platform else { return }
    // 插件管理已并入统一设置页的管理 tab（原独立管理窗口不再单独开窗）。
    HostSettingsPageWindow.present(platform: platform, selection: .pluginManagement)
  }

  @objc private func openSettings() {
    guard let platform else { return }
    HostSettingsPageWindow.present(platform: platform)
  }

  /// 打开统一命令面板（菜单与 ⌥Space 热键共用；先刷新已启用插件命令目录）。
  @objc private func showCommandPalette() {
    platform?.extensionHostComposition.showCommandPalette()
  }

  /// 挂接全局 ⌥Space 热键：仅真实启动副作用模式注册（测试模式不触达系统）。
  private func installCommandPaletteHotkeyIfNeeded() {
    guard HostAppRuntime.shouldRunAppStartupSideEffects, commandPaletteHotkeyMonitors.isEmpty else { return }
    let handler: (NSEvent) -> Void = { [weak self] event in
      guard event.keyCode == 49, event.modifierFlags.contains(.option),
        !event.modifierFlags.contains(.command), !event.modifierFlags.contains(.control) else { return }
      MainActor.assumeIsolated { self?.showCommandPalette() }
    }
    if let global = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: handler) {
      commandPaletteHotkeyMonitors.append(global)
    }
    if let local = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { event in
      handler(event)
      return event
    }) {
      commandPaletteHotkeyMonitors.append(local)
    }
  }

  /// status-bar.update 回流：携带 title 时刷新菜单栏标题（其余字段由标题槽配置驱动）。
  private func applyStatusBarUpdate(_ input: JSONValue) {
    guard case .object(let object) = input, case .string(let title)? = object["title"] else { return }
    setStatusTitle(title)
  }

  @objc private func quit() { NSApp.terminate(nil) }
  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    openManagement()
    return true
  }

  func applicationWillTerminate(_ notification: Notification) {
    if let activationObserver { DistributedNotificationCenter.default().removeObserver(activationObserver) }
    for monitor in commandPaletteHotkeyMonitors { NSEvent.removeMonitor(monitor) }
    commandPaletteHotkeyMonitors.removeAll()
    // 插件热键监听同步移除（优雅停机路径已在装配层移除，此处幂等兜底）。
    platform?.extensionHostComposition.hotkeyRegistry.removeAllMonitors()
  }

  // 菜单栏常驻应用：插件管理/设置等窗口只是临时面板，关掉最后一个
  // 窗口不应退出宿主；退出只经状态栏菜单的「退出 MacTool」。
  // 前提是经典 AppKit 主循环（见 MacToolApp.swift）：SwiftUI App 场景
  // 生命周期会绕过本委托直接终止，此回调在彼时不被咨询。
  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    guard let platform else { return .terminateNow }
    terminationBarrier.begin(shutdown: {
      // 先停 MCP 网关 → 宿主优雅停机 → 关闭共享 Extension Host（见平台 shutdown）。
      await platform.shutdown()
    }, reply: {
      self.platform = nil
      sender.reply(toApplicationShouldTerminate: true)
    })
    return .terminateLater
  }
}

/// 外观监听视图：viewDidChangeEffectiveAppearance 是系统推荐的外观变化回调
/// （置于隐形小窗中常驻，回调时触发标题槽按新外观重绘）。
@MainActor
private final class TitleSlotAppearanceWatcherView: NSView {
  var onEffectiveAppearanceChange: (() -> Void)?

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    onEffectiveAppearanceChange?()
  }
}
