import AppKit
import CryptoKit
import Observation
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
    var operationError: String?
    var noticeMessage: String?
    var fullHistory = false
    var fileSize: String { library?.fileSize ?? "" }

    private var library: ClipboardLibrary?
    private var panel: NSPanel?
    private var priorApplication: NSRunningApplication?
    private var timer: Timer?
    private var backupTimer: Timer?
    private var sequenceTask: Task<Void, Never>?
    private var monitoring = false
    private var entriesStale = false
    private var schedule = ClipboardPollPolicy()
    private var lastPasteboardChange = -1
    private let preferences = UserDefaults.standard
    private let pasteboard = NSPasteboard.general
    private let pasteActivation = PasteActivationWaiter()

    func boot() {
        preferences.register(defaults: [
            "historySize": 200, "clipboardCheckInterval": 0.15, "pasteByDefault": false,
            "mactool.clipboard.backupIntervalHours": 24, "mactool.clipboard.backupRetention": 7,
            "mactool.clipboard.pasteSequenceInterval": 0.6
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
            reload()
        } catch {
            recoveryError = error.localizedDescription
        }
        if AppRuntime.shouldRunAppStartupSideEffects {
            GlobalHotkeys.shared.onKeyDown(for: .clipboardHistory) { [weak self] in
                if self?.isEnabled == true { self?.togglePopup() }
            }
            if isEnabled { start() }
        }
    }

    func start() {
        guard !monitoring, library != nil else { return }
        GlobalHotkeys.shared.enable(.clipboardHistory)
        lastPasteboardChange = pasteboard.changeCount
        schedule = makeSchedule()
        monitoring = true
        scheduleNextPoll(in: schedule.delay(at: now))
        startBackupTimer()
        runScheduledBackupIfDue()
    }

    func stop() {
        monitoring = false
        timer?.invalidate()
        timer = nil
        backupTimer?.invalidate()
        backupTimer = nil
        sequenceTask?.cancel()
        sequenceTask = nil
        GlobalHotkeys.shared.disable(.clipboardHistory)
        panel?.close()
    }

    func applicationWillTerminate() {
        stop()
        if preferences.bool(forKey: "clearOnQuit") { clear(includePinned: false) }
    }

    @objc func openSettings() { UnifiedSettings.shared.showPane(.clipboardGeneral) }

    func menuActions() -> [NSMenuItem] {
        let item = NSMenuItem(title: String(localized: "显示剪贴板历史"), action: #selector(togglePopup), keyEquivalent: "")
        item.target = self
        return [item]
    }

    @objc func togglePopup() {
        guard isEnabled else { return }
        guard library != nil else {
            UnifiedSettings.shared.showPane(.clipboardStorage)
            return
        }
        if panel?.isVisible == true {
            panel?.close()
            return
        }
        fullHistory = false
        if entriesStale { reload() }
        priorApplication = NSWorkspace.shared.frontmostApplication
        let panel = panel ?? makePanel()
        self.panel = panel
        resizePanel()
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func setFullHistory(_ full: Bool) {
        fullHistory = full
        resizePanel()
    }

    func windowWillClose(_ notification: Notification) { fullHistory = false }

    func refreshTimer() {
        guard monitoring else { return }
        schedule = makeSchedule()
        scheduleNextPoll(in: schedule.delay(at: now))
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

    func applyRetention() {
        change { try $0.trim(limit: historyLimit, retentionDays: retentionDays) }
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

    func savePhrase(_ phrase: ClipPhrase) { change { try $0.savePhrase(phrase) } }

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
        let window = NSPanel(contentRect: .zero, styleMask: [.titled, .closable, .utilityWindow, .resizable],
                             backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.title = title
        window.identifier = NSUserInterfaceItemIdentifier("clipboard-panel")
        window.contentViewController = NSHostingController(rootView: ClipboardPanelView(controller: self))
        window.delegate = self
        return window
    }

    private func resizePanel() {
        guard let panel else { return }
        let width: CGFloat = fullHistory ? 720 : 380
        let height: CGFloat = fullHistory ? 500 : 420
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main else { return }
        let bounds = screen.visibleFrame
        let origin: CGPoint
        if preferences.string(forKey: "popupPosition") == "center" || fullHistory {
            origin = CGPoint(x: bounds.midX - width / 2, y: bounds.midY - height / 2)
        } else {
            origin = CGPoint(x: min(bounds.maxX - width, max(bounds.minX, mouse.x - width / 2)),
                             y: min(bounds.maxY - height, max(bounds.minY, mouse.y - height - 8)))
        }
        panel.setFrame(CGRect(origin: origin, size: CGSize(width: width, height: height)), display: true)
    }

    // MARK: - Import, export and scheduled backup

    /// Exports history, pins, collections and quick phrases as one JSON archive
    /// that `importHistory()` restores completely.
    func exportHistory() {
        guard let library else { return }
        let panel = NSSavePanel()
        panel.title = "导出剪贴板历史"
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "MacTool-Clipboard-\(Self.timestamp()).json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try library.writeArchive(to: url)
            noticeMessage = "已导出到 \(url.lastPathComponent)"
        } catch {
            operationError = error.localizedDescription
        }
    }

    func importHistory() {
        guard let library else { return }
        let panel = NSOpenPanel()
        panel.title = "导入剪贴板历史"
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let archive = try ClipboardArchive.decode(try Data(contentsOf: url))
            let summary = try library.importArchive(archive)
            reload()
            noticeMessage = summary.description
        } catch {
            operationError = error.localizedDescription
        }
    }

    /// Copies the live database into the backup folder, then prunes old
    /// automatic snapshots.
    func performBackup() {
        guard let library, let source = library.databaseURL else { return }
        let directory = ClipboardLibrary.directory.appending(path: "Clipboard Backups", directoryHint: .isDirectory)
        let destination = directory.appending(path: ClipboardBackupSchedule.fileName(for: Date()))
        let retention = max(1, preferences.integer(forKey: "mactool.clipboard.backupRetention"))
        Task.detached(priority: .utility) { [source, destination] in
            let outcome = Result { try Self.createBackup(from: source, to: destination) }
            await MainActor.run {
                self.finishBackup(outcome, destination: destination, directory: directory, retention: retention)
            }
        }
    }

    /// Runs off the main actor: a large history takes long enough that the
    /// backup must not block the panel.
    nonisolated private static func createBackup(from source: URL, to destination: URL) throws {
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(),
                                                withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try SQLiteBackup.create(from: source, at: destination)
    }

    private func finishBackup(_ outcome: Result<Void, Error>, destination: URL, directory: URL, retention: Int) {
        switch outcome {
        case .success:
            preferences.set(Date(), forKey: "mactool.clipboard.lastBackup")
            pruneBackups(in: directory, keep: retention)
            noticeMessage = "已创建备份 \(destination.lastPathComponent)"
        case let .failure(error):
            operationError = error.localizedDescription
        }
    }

    func runScheduledBackupIfDue(now: Date = Date()) {
        let hours = preferences.integer(forKey: "mactool.clipboard.backupIntervalHours")
        let last = preferences.object(forKey: "mactool.clipboard.lastBackup") as? Date
        guard ClipboardBackupSchedule.isDue(lastBackup: last, now: now, intervalHours: hours) else { return }
        performBackup()
    }

    var lastBackupDescription: String {
        guard let date = preferences.object(forKey: "mactool.clipboard.lastBackup") as? Date else { return "尚未备份" }
        return Self.dateFormatter.string(from: date)
    }

    private func pruneBackups(in directory: URL, keep: Int) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for expired in ClipboardBackupSchedule.expiredBackups(names: names, keep: keep) {
            try? FileManager.default.removeItem(at: directory.appending(path: expired))
        }
    }

    private func startBackupTimer() {
        backupTimer?.invalidate()
        let next = Timer(timeInterval: 300, target: self, selector: #selector(checkBackup), userInfo: nil, repeats: true)
        next.tolerance = 30
        backupTimer = next
        RunLoop.main.add(next, forMode: .common)
    }

    @objc private func checkBackup() { runScheduledBackupIfDue() }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    private static func timestamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmm"
        return formatter.string(from: Date())
    }

    private var historyLimit: Int { min(5000, max(1, preferences.integer(forKey: "historySize"))) }
    private var retentionDays: Int { max(0, preferences.integer(forKey: "mactool.clipboard.retention")) }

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

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    private var sequenceGap: TimeInterval {
        min(5, max(0.1, preferences.double(forKey: "mactool.clipboard.pasteSequenceInterval")))
    }

    private func makeSchedule() -> ClipboardPollPolicy {
        let configured = min(10, max(0.1, preferences.double(forKey: "clipboardCheckInterval")))
        var policy = ClipboardPollPolicy(now: now)
        policy.activeInterval = configured
        policy.burstInterval = min(configured, max(0.05, configured * 0.66))
        policy.idleInterval = max(0.5, configured)
        return policy
    }

    /// One-shot timer instead of a repeating one: every cycle re-evaluates the
    /// adaptive interval, so a busy clipboard is polled quickly and an idle one
    /// is not.
    private func scheduleNextPoll(in delay: TimeInterval) {
        timer?.invalidate()
        guard monitoring else { return }
        let next = Timer(timeInterval: delay, target: self, selector: #selector(pollPasteboard), userInfo: nil, repeats: false)
        next.tolerance = delay * 0.2
        timer = next
        RunLoop.main.add(next, forMode: .common)
    }

    @objc private func pollPasteboard() {
        let generation = pasteboard.changeCount
        if generation != lastPasteboardChange {
            lastPasteboardChange = generation
            schedule.noteChange(at: now)
            captureIfEligible()
        }
        scheduleNextPoll(in: schedule.delay(at: now))
    }

    private func captureIfEligible() {
        guard !preferences.bool(forKey: "ignoreEvents") else {
            if preferences.bool(forKey: "ignoreOnlyNextEvent") {
                preferences.set(false, forKey: "ignoreOnlyNextEvent")
                preferences.set(false, forKey: "ignoreEvents")
            }
            return
        }
        guard let library else { return }
        let source = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
        let excludedApps = preferences.stringArray(forKey: "ignoredApps") ?? []
        let allowlist = preferences.bool(forKey: "ignoreAllAppsExceptListed")
        guard allowlist == excludedApps.contains(source) else { return }
        guard let capture = ClipboardCapture.read(pasteboard, preferences: preferences) else { return }
        do {
            try library.record(title: capture.title, source: source, kind: capture.kind,
                               formats: capture.items, fingerprint: capture.fingerprint,
                               limit: historyLimit, retentionDays: retentionDays)
            entriesStale = true
            if panel?.isVisible == true { reload() }
        } catch {
            operationError = error.localizedDescription
        }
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
