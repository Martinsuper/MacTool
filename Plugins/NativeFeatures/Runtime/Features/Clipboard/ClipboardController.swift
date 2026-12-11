#if MACTOOL_FEATURE_CLIPBOARD || MACTOOL_UI_TEST_HOST
import AppKit
import CryptoKit
import NativeFeatureContracts
import Observation
import PluginSDK
import SwiftUI
import UniformTypeIdentifiers

extension GlobalHotkeys.Name {
    static let clipboardHistory = Self("popup", initial: Hotkey(key: 8, modifiers: [.command, .shift]))
}

@MainActor
@Observable
final class ClipboardController: NSObject, Feature, NSWindowDelegate {
    let id: FeatureID = .clipboard
    let title = String(localized: "剪贴板历史")

    var isEnabled: Bool {
        get { FeatureFlags.isEnabled(id) }
        set { FeatureFlags.setEnabled(id, newValue) }
    }

    weak var statusBarButton: NSStatusBarButton?
    private(set) var entries: [ClipEntry] = []
    private(set) var collections: [ClipCollection] = []
    private(set) var relations: [String: Set<String>] = [:]
    private(set) var phrases: [ClipPhrase] = []
    private(set) var recoveryError: String?
    /// FTS results for the current panel query; `nil` means the unfiltered list.
    private(set) var searchResults: [ClipEntry]?
    private(set) var lastSearchDuration: TimeInterval = 0
    private var activeQuery = ""
    /// 异步搜索代次：旧查询迟到时丢弃，避免覆盖新查询结果。
    private var searchGeneration = 0
    /// 异步采集在飞标记：串行化 record，避免轮询重叠并发写。
    var captureInFlight = false
    var operationError: String?
    var noticeMessage: String?
    var fullHistory = false
    private(set) var presentationID = UUID()
    var fileSize: String { library?.fileSize ?? "" }

    var library: ClipboardLibrary?
    var panel: NSPanel?
    private var priorApplication: NSRunningApplication?
    var timer: Timer?
    private var sequenceTask: Task<Void, Never>?
    var monitoring = false
    var entriesStale = false
    var schedule = ClipboardPollPolicy()
    var lastPasteboardChange = -1
    let preferences = UserDefaults.standard
    /// 标量设置同步层（宿主存储 ↔ UserDefaults，见 SettingsMirrorSync）：
    /// 激活时由进程入口注入 context.settings 后创建，未注入时全部设置仍走本地缺省。
    var settingsSync: SettingsMirrorSync?
    let pasteboard = NSPasteboard.general
    private let pasteActivation = PasteActivationWaiter()

    func boot() {
        preferences.register(defaults: [
            "historySize": 200, "clipboardCheckInterval": 0.15, "pasteByDefault": false,
            "mactool.clipboard.pasteSequenceInterval": 0.6,
            // 新用户默认只保留 30 天（注册默认值不覆盖用户显式设置，含选 0「按容量」）。
            "mactool.clipboard.retention": 30
        ])
        if AppRuntime.shouldRunAppStartupSideEffects,
           preferences.object(forKey: "mactool.clipboard.types") == nil,
           let previous = preferences.stringArray(forKey: "enabledPasteboardTypes") {
            let stored = Set(previous)
            let groups = [
                "text": ["public.utf8-plain-text", "public.rtf", "public.html", "public.url"],
                "image": ["public.png", "public.tiff", "public.jpeg"],
                "file": ["public.file-url"]
            ]
            if previous.isEmpty || groups.values.contains(where: { !stored.isDisjoint(with: $0) }) {
                preferences.set(groups.keys.filter { !stored.isDisjoint(with: groups[$0] ?? []) }, forKey: "mactool.clipboard.types")
            }
        }
        do {
            library = try ClipboardLibrary(persistent: AppRuntime.shouldRunAppStartupSideEffects)
            if AppRuntime.isRunningUITest, CommandLine.arguments.contains("--ui-test-seed-clipboard") {
                try seedPanelUITestHistory()
            }
            if let notice = library?.recoveryNotice, AppRuntime.shouldRunAppStartupSideEffects {
                AppNoticeCenter.shared.show(notice)
            }
            reload()
        } catch {
            recoveryError = error.localizedDescription
        }
        if AppRuntime.shouldRunAppStartupSideEffects {
            GlobalHotkeys.shared.onKeyDown(for: .clipboardHistory) { [weak self] in
                if self?.isEnabled == true { self?.togglePopup() }
            }
        }
    }

    func start() {
        guard !monitoring, library != nil else { return }
        GlobalHotkeys.shared.enable(.clipboardHistory)
        lastPasteboardChange = pasteboard.changeCount
        schedule = makeSchedule()
        monitoring = true
        scheduleNextPoll(in: schedule.delay(at: now))
    }

    /// 注入宿主设置存储并启动双向同步（激活时由 NativeFeatureInstance 调用）：
    /// 先把 UserDefaults 既有显式值迁入存储，再镜像存储值回本地并开始监听两侧变化。
    func attachSettings(_ access: any SettingsAccess) async {
        guard let sync = try? SettingsMirrorSync(
            access: access,
            routeRaw: NativeFeatureCatalog.clipboardSettingsRouteRaw,
            fields: Self.declarativeFields(defaults: preferences),
            onApply: { [weak self] in self?.settingsDidChangeFromStore() }
        ) else { return }
        settingsSync?.stop()
        settingsSync = sync
        await sync.start()
    }

    /// 声明式标量字段：短键（存储/表单）→ 本地 UserDefaults 键（与既有读取点一致）。
    private static func declarativeFields(defaults: UserDefaults) -> [SettingsMirrorSync.Field] {
        typealias Field = SettingsMirrorSync.Field
        return [
            SettingsMirrorSync.defaultsField(shortKey: "pauseRecording", defaultsKey: "ignoreEvents", kind: .bool, defaults: defaults),
            SettingsMirrorSync.defaultsField(shortKey: "pasteByDefault", defaultsKey: "pasteByDefault", kind: .bool, defaults: defaults),
            SettingsMirrorSync.defaultsField(shortKey: "pasteSequenceInterval", defaultsKey: "mactool.clipboard.pasteSequenceInterval", kind: .number, defaults: defaults),
            SettingsMirrorSync.defaultsField(shortKey: "checkInterval", defaultsKey: "clipboardCheckInterval", kind: .number, defaults: defaults),
            SettingsMirrorSync.defaultsField(shortKey: "historySize", defaultsKey: "historySize", kind: .integer, defaults: defaults),
            SettingsMirrorSync.defaultsField(shortKey: "retentionDays", defaultsKey: "mactool.clipboard.retention", kind: .integer, defaults: defaults),
            SettingsMirrorSync.defaultsField(shortKey: "clearOnQuit", defaultsKey: "clearOnQuit", kind: .bool, defaults: defaults),
            SettingsMirrorSync.defaultsField(shortKey: "clearSystemClipboard", defaultsKey: "clearSystemClipboard", kind: .bool, defaults: defaults),
            SettingsMirrorSync.defaultsField(shortKey: "onlyRecordListedApps", defaultsKey: "ignoreAllAppsExceptListed", kind: .bool, defaults: defaults),
            SettingsMirrorSync.defaultsField(shortKey: "popupPosition", defaultsKey: "popupPosition", kind: .string, defaults: defaults),
            SettingsMirrorSync.defaultsField(shortKey: "compactCount", defaultsKey: "mactool.clipboard.compactCount", kind: .integer, defaults: defaults)
        ]
    }

    /// 存储值镜像进 UserDefaults 后回调：间隔与保留策略立即按新值生效。
    func settingsDidChangeFromStore() {
        refreshTimer()
        applyRetention()
    }

    func stop() {
        settingsSync?.stop()
        settingsSync = nil
        monitoring = false
        timer?.invalidate()
        timer = nil
        sequenceTask?.cancel()
        sequenceTask = nil
        GlobalHotkeys.shared.disable(.clipboardHistory)
        panel?.close()
    }

    func applicationWillTerminate() {
        stop()
        if preferences.bool(forKey: "clearOnQuit") { clear(includePinned: false) }
    }

    /// 打开设置改指宿主统一页剪贴板 tab（标量走声明式贡献，列表/动作走 manage，
    /// 见 NativeFeatureCatalog）：生产进程发宿主激活通知请求宿主打开对应 tab；
    /// 测试 harness 是单体宿主、无宿主进程，仍用插件内窗口（pane 仅此分支生效）。
    @objc func openSettings() { requestSettingsPane(.clipboardGeneral) }

    private func requestSettingsPane(_ pane: SettingsPaneID) {
        if Bundle.main.object(forInfoDictionaryKey: "MacToolFeatureID") as? String == "test-harness" {
            UnifiedSettings.shared.showPane(pane)
            return
        }
        DistributedNotificationCenter.default().post(
            name: Notification.Name("com.mactool.MacTool.activateExistingInstance"),
            object: nil,
            userInfo: [
                "mactoolHostAction": "settings",
                "mactoolHostPluginID": "com.mactool.feature.clipboard",
            ])
    }

    func menuActions() -> [NSMenuItem] {
        let item = NSMenuItem(title: String(localized: "最近剪贴板"), action: #selector(togglePopup), keyEquivalent: "")
        item.target = self
        item.showShortcut(for: .clipboardHistory)
        return [item]
    }

    @objc func togglePopup() {
        guard isEnabled else { return }
        guard library != nil else {
            // 历史不可用时去设置页看故障面：生产进宿主页 manage 错误描述，harness 回存储页。
            requestSettingsPane(.clipboardStorage)
            return
        }
        if panel?.isVisible == true, panel?.isKeyWindow == true, panel?.isOnActiveSpace == true {
            panel?.close()
            return
        }
        fullHistory = false
        presentationID = UUID()
        updateSearch("")
        if monitoring { capturePendingChange() }
        if entriesStale { reloadAsync() }
        let frontmost = NSWorkspace.shared.frontmostApplication
        if frontmost?.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            priorApplication = frontmost
        }
        let panel = panel ?? makePanel()
        self.panel = panel
        resizePanel()
        panel.makeKeyAndOrderFront(nil)
    }

    func setFullHistory(_ full: Bool) {
        fullHistory = full
        resizePanel()
    }

    func windowWillClose(_ notification: Notification) { fullHistory = false }

    /// 失焦即收起：面板外点击会让它被取消 key 状态，借此关闭弹层，
    /// 避免列表在用户切走后一直悬浮在屏幕上。
    func windowDidResignKey(_ notification: Notification) {
        guard let panel, panel.isVisible else { return }
        panel.close()
    }

    func revealFiles() { NSWorkspace.shared.open(ClipboardLibrary.directory) }

    /// Reloads entries, collections and phrases. Called on panel open and after
    /// structural edits; the capture path avoids it so a copy never pays for a
    /// full library read.
    func reload() {
        guard let library else { return }
        do {
            entries = try library.entries()
            collections = try library.collections()
            relations = try library.membership()
            phrases = try library.phrases()
            entriesStale = false
            if !activeQuery.isEmpty { updateSearch(activeQuery) }
        } catch {
            operationError = error.localizedDescription
        }
    }

    /// Runs a full-text search for the panel. Kept on the controller so the
    /// query cost and last results are observable.
    func updateSearch(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        activeQuery = trimmed
        guard !trimmed.isEmpty else {
            searchResults = nil
            lastSearchDuration = 0
            return
        }
        guard let library else {
            searchResults = []
            return
        }
        let started = ProcessInfo.processInfo.systemUptime
        do {
            searchResults = try library.search(trimmed)
        } catch {
            searchResults = []
            operationError = error.localizedDescription
        }
        lastSearchDuration = ProcessInfo.processInfo.systemUptime - started
    }

    /// 异步刷新：快照在库串行队列读取，主线程只在结果回来后赋值。
    /// 同步 `reload()` 保留给管理协议/测试的同步语义路径。
    func reloadAsync() {
        guard let library else { return }
        Task { [weak self, library] in
            guard let self else { return }
            do {
                let snapshot = try await library.loadSnapshotAsync()
                entries = snapshot.entries
                collections = snapshot.collections
                relations = snapshot.membership
                phrases = snapshot.phrases
                entriesStale = false
                if !activeQuery.isEmpty { updateSearchAsync(activeQuery) }
            } catch {
                operationError = error.localizedDescription
            }
        }
    }

    /// 异步搜索：带代次校验，旧查询结果不覆盖新查询。
    func updateSearchAsync(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        activeQuery = trimmed
        searchGeneration += 1
        let generation = searchGeneration
        guard !trimmed.isEmpty else {
            searchResults = nil
            lastSearchDuration = 0
            return
        }
        guard let library else {
            searchResults = []
            return
        }
        let started = ProcessInfo.processInfo.systemUptime
        Task { [weak self, library] in
            guard let self else { return }
            do {
                let result = try await library.searchAsync(trimmed)
                guard generation == searchGeneration else { return }
                searchResults = result
                lastSearchDuration = ProcessInfo.processInfo.systemUptime - started
            } catch {
                guard generation == searchGeneration else { return }
                searchResults = []
                operationError = error.localizedDescription
                lastSearchDuration = ProcessInfo.processInfo.systemUptime - started
            }
        }
    }

    func applyRetention() {
        guard let library else { return }
        let limit = historyLimit
        let days = retentionDays
        Task { [weak self, library] in
            guard let self else { return }
            do {
                try await library.trimAsync(limit: limit, retentionDays: days)
                reloadAsync()
            } catch {
                operationError = error.localizedDescription
            }
        }
    }

    func pin(_ entry: ClipEntry) { change { try $0.pin(entry) } }

    func delete(_ entry: ClipEntry) { change { try $0.delete(entry) } }

    func clear(includePinned: Bool) {
        guard library != nil else { return }
        change { try $0.clear(includePinned: includePinned) }
        if operationError == nil && preferences.bool(forKey: "clearSystemClipboard") {
            lastPasteboardChange = pasteboard.clearContents()
        }
    }

    func updateCollection(id: String = UUID().uuidString, name: String) {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else { return }
        change { try $0.saveCollection(id: id, name: cleanName) }
    }

    func deleteCollection(_ collection: ClipCollection) { change { try $0.deleteCollection(collection.id) } }

    func toggleMembership(_ entry: ClipEntry, _ collection: ClipCollection) {
        change { try $0.toggleMembership(entry: entry.id, collection: collection.id) }
    }

    func deletePhrase(_ phrase: ClipPhrase) { change { try $0.deletePhrase(phrase.id) } }

    func preview(_ entry: ClipEntry) -> ClipPreview {
        guard let data = try? library?.formats(id: entry.id) else { return .text(entry.title) }
        for item in data {
            for type in [NSPasteboard.PasteboardType.png, .tiff, .init("public.jpeg")] {
                if let bytes = item[type.rawValue], let image = NSImage(data: bytes) { return .image(image) }
            }
        }
        let text = data.compactMap { data in
            [NSPasteboard.PasteboardType.string, .fileURL].compactMap { type in
                data[type.rawValue].flatMap { String(data: $0, encoding: .utf8) }
            }.first
        }.joined(separator: "\n")
        return .text(text.isEmpty ? entry.title : text)
    }

    func copy(_ entry: ClipEntry, plainText: Bool = false, shouldPaste: Bool? = nil) {
        guard let data = try? library?.formats(id: entry.id), !data.isEmpty else { return }
        if plainText {
            if case let .text(text) = preview(entry) { copyText(text, shouldPaste: shouldPaste) }
            return
        }
        write(data)
        finishCopy(paste: shouldPaste ?? preferences.bool(forKey: "pasteByDefault"))
    }

    func copyText(_ text: String, shouldPaste: Bool? = nil) {
        guard !text.isEmpty else { return }
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        finishCopy(paste: shouldPaste ?? preferences.bool(forKey: "pasteByDefault"))
    }

    /// Copies the selected entries one after another, pasting each into the
    /// previously active app. Used for form filling and repeated transcription.
    func pasteSequence(_ selection: Set<String>) {
        let items = ClipboardPastePlanner.orderedSelection(selection, entries: entries)
        guard !items.isEmpty, library != nil else { return }
        sequenceTask?.cancel()
        let shouldPaste = preferences.bool(forKey: "pasteByDefault")
        let gap = sequenceGap
        let previous = priorApplication
        panel?.close()
        if previous?.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            previous?.activate()
        }
        sequenceTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for (index, entry) in items.enumerated() {
                guard !Task.isCancelled else { return }
                guard let payload = try? self.library?.formats(id: entry.id), !payload.isEmpty else { continue }
                self.write(payload)
                self.lastPasteboardChange = self.pasteboard.changeCount
                if shouldPaste, let previous {
                    guard await self.sendPaste(to: previous.processIdentifier) else {
                        AppNoticeCenter.shared.show(String(localized: "已复制到剪贴板，但未能激活目标应用，未自动粘贴。"))
                        return
                    }
                }
                if index < items.count - 1, gap > 0 {
                    try? await Task.sleep(for: .milliseconds(Int(gap * 1_000)))
                }
            }
        }
    }

    /// Joins every selected text entry into a single pasteboard payload and
    /// pastes it once.
    func pasteBatch(_ selection: Set<String>) {
        let items = ClipboardPastePlanner.orderedSelection(selection, entries: entries)
        let texts = items.compactMap { entry -> String? in
            guard entry.kind == .text, case let .text(value) = preview(entry) else { return nil }
            return value
        }
        let joined = ClipboardPastePlanner.batchText(texts)
        guard !joined.isEmpty else { return }
        copyText(joined)
    }

    private func write(_ itemFormats: [[String: Data]]) {
        let items = itemFormats.compactMap { formats -> NSPasteboardItem? in
            let item = NSPasteboardItem()
            for (type, payload) in formats { item.setData(payload, forType: .init(type)) }
            return item.types.isEmpty ? nil : item
        }
        guard !items.isEmpty else { return }
        pasteboard.clearContents()
        pasteboard.writeObjects(items)
    }

    private func finishCopy(paste: Bool) {
        lastPasteboardChange = pasteboard.changeCount
        let previous = priorApplication
        panel?.close()
        if previous?.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            previous?.activate()
        }
        guard paste, let previous, previous.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
        guard AXIsProcessTrusted() else {
            AppNoticeCenter.shared.show(String(localized: "已复制到剪贴板。自动粘贴需要「辅助功能」权限。"))
            return
        }
        let target = previous.processIdentifier
        Task { @MainActor in
            // 目标应用激活是异步的：确认它真的到了前台再发 Cmd+V，避免按键投递到错误的应用。
            guard await sendPaste(to: target) else {
                AppNoticeCenter.shared.show(String(localized: "已复制到剪贴板，但未能激活目标应用，未自动粘贴。"))
                return
            }
        }
    }

    /// 向前台目标应用发送 ⌘V：先确认目标应用真的到了前台再投递按键（M0 加固口径，
    /// 单次粘贴与序列粘贴共用）。返回 false 表示目标未就绪，调用方回退为提示。
    private func sendPaste(to target: pid_t) async -> Bool {
        guard await pasteActivation.wait(for: target),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == target,
              !Task.isCancelled else { return false }
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: down)
            event?.flags = .maskCommand
            event?.postToPid(target)
        }
        return true
    }

    private func makePanel() -> NSPanel {
        let window = ClipboardHistoryPanel(contentRect: .zero, styleMask: [.titled, .closable, .utilityWindow, .resizable, .nonactivatingPanel],
                             backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.hidesOnDeactivate = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.title = title
        window.identifier = NSUserInterfaceItemIdentifier("clipboard-panel")
        window.contentViewController = NSHostingController(rootView: ClipboardPanelRoot(controller: self))
        window.delegate = self
        return window
    }

    private func resizePanel() {
        guard let panel else { return }
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main else { return }
        let bounds = screen.visibleFrame
        let width: CGFloat = min(fullHistory ? 800 : 660, bounds.width)
        let height: CGFloat = min(fullHistory ? 500 : 420, bounds.height)
        let origin: CGPoint
        if preferences.string(forKey: "popupPosition") == "center" || fullHistory {
            origin = CGPoint(x: bounds.midX - width / 2, y: bounds.midY - height / 2)
        } else {
            origin = CGPoint(x: min(bounds.maxX - width, max(bounds.minX, mouse.x - width / 2)),
                             y: min(bounds.maxY - height, max(bounds.minY, mouse.y - height - 8)))
        }
        panel.setFrame(CGRect(origin: origin, size: CGSize(width: width, height: height)), display: true)
    }

    // MARK: - Import and export

    static func timestamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmm"
        return formatter.string(from: Date())
    }

    var historyLimit: Int { min(5000, max(1, preferences.integer(forKey: "historySize"))) }
    var retentionDays: Int { max(0, preferences.integer(forKey: "mactool.clipboard.retention")) }

    private func change(_ operation: (ClipboardLibrary) throws -> Void) {
        guard let library else { return }
        operationError = nil
        do {
            try operation(library)
            reload()
        } catch {
            operationError = error.localizedDescription
        }
    }

    var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    private var sequenceGap: TimeInterval {
        min(5, max(0.1, preferences.double(forKey: "mactool.clipboard.pasteSequenceInterval")))
    }
}

enum ClipPreview {
    case text(String)
    case image(NSImage)
}

@MainActor
struct ClipboardCapture {
    let items: [[String: Data]]
    let title: String
    let kind: ClipEntry.Kind
    let fingerprint: String

    /// 系统与第三方应用用来标记「机密 / 临时」内容的粘贴板类型，命中即不写入历史。
    static let concealedTypes: Set<String> = [
        "org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType",
        "org.nspasteboard.AutoGeneratedType", "com.agilebits.onepassword",
        "Pasteboard generator type", "com.typeit4me.clipping",
        "de.petermaurer.TransientPasteboardType", "net.antelle.keeweb"
    ]

    static func read(_ board: NSPasteboard, preferences: UserDefaults) -> Self? {
        guard let boardItems = board.pasteboardItems, !boardItems.isEmpty else { return nil }
        let excluded = Self.concealedTypes.union(preferences.stringArray(forKey: "ignoredPasteboardTypes") ?? [])
        guard !boardItems.contains(where: { $0.types.contains(where: { excluded.contains($0.rawValue) }) }) else { return nil }

        let enabled = preferences.stringArray(forKey: "mactool.clipboard.types") ?? ["text", "image", "file"]
        let types: [(ClipEntry.Kind, [NSPasteboard.PasteboardType])] = [
            (.text, [.string, .rtf, .html, .URL]),
            (.image, [.png, .tiff, .init("public.jpeg")]),
            (.file, [.fileURL])
        ]
        var bytes = 0
        var result: [[String: Data]] = []
        var kinds = Set<String>()
        for item in boardItems.prefix(100) {
            var formats: [String: Data] = [:]
            for (kind, candidates) in types where enabled.contains(kind.rawValue) {
                for type in candidates {
                    guard let data = item.data(forType: type) else { continue }
                    bytes += data.count
                    guard bytes <= 32 * 1024 * 1024 else { return nil }
                    kinds.insert(kind.rawValue)
                    formats[type.rawValue] = data
                }
            }
            if !formats.isEmpty { result.append(formats) }
        }
        guard !result.isEmpty, board.changeCount >= 0 else { return nil }
        let kind: ClipEntry.Kind = kinds.contains("file") ? .file : (kinds.contains("image") ? .image : .text)
        let plain = result.compactMap { $0[NSPasteboard.PasteboardType.string.rawValue] }
            .compactMap { String(data: $0, encoding: .utf8) }.joined(separator: "\n")
        let exclusions = preferences.stringArray(forKey: "ignoreRegexp") ?? []
        if !plain.isEmpty, exclusions.contains(where: {
            guard let expression = try? NSRegularExpression(pattern: $0) else { return false }
            return expression.firstMatch(in: plain, range: NSRange(plain.startIndex..., in: plain)) != nil
        }) { return nil }

        let title: String
        if kind == .file {
            let names = result.compactMap { $0[NSPasteboard.PasteboardType.fileURL.rawValue] }
                .compactMap { String(data: $0, encoding: .utf8) }
                .map { URL(string: $0)?.lastPathComponent ?? $0 }
            title = names.joined(separator: "，")
        } else {
            title = plain.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var hash = SHA256()
        for formats in result {
            var count = UInt64(formats.count).bigEndian
            withUnsafeBytes(of: &count) { hash.update(bufferPointer: $0) }
            for type in formats.keys.sorted() {
                guard let data = formats[type] else { continue }
                hash.update(data: Data(type.utf8))
                var length = UInt64(data.count).bigEndian
                withUnsafeBytes(of: &length) { hash.update(bufferPointer: $0) }
                hash.update(data: data)
            }
        }
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        return Self(items: result, title: title.isEmpty ? kind.name : String(title.prefix(1500)), kind: kind, fingerprint: digest)
    }
}

#endif
