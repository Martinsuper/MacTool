import AppKit

/// 剪贴板导入导出与定时备份。
///
/// 从 `ClipboardController` 拆出，保持文件与类体长度在 SwiftLint 门禁之内；
/// 行为与拆分前一致。

extension ClipboardController {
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

    func startBackupTimer() {
        backupTimer?.invalidate()
        let next = Timer(timeInterval: 300, target: self, selector: #selector(checkBackup), userInfo: nil, repeats: true)
        next.tolerance = 30
        backupTimer = next
        RunLoop.main.add(next, forMode: .common)
    }

    @objc private func checkBackup() { runScheduledBackupIfDue() }
}
