#if MACTOOL_FEATURE_CLIPBOARD || MACTOOL_UI_TEST_HOST
import AppKit

/// 剪贴板手动导入导出。
///
/// 从 `ClipboardController` 拆出，保持文件与类体长度在 SwiftLint 门禁之内；
/// 行为与拆分前一致。

extension ClipboardController {
    /// Exports history, pins, collections and quick phrases as one JSON archive
    /// that `importHistory()` restores completely.
    func exportHistory() {
        guard let library else { return }
        let alert = NSAlert()
        alert.messageText = "导出明文剪贴板历史？"
        alert.informativeText = "导出的 JSON 包含全部历史明文（可能含密码、验证码与 API Key），任何能打开该文件的人都可读取。建议导出后妥善保管，恢复完成后及时删除。"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "继续导出")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let panel = NSSavePanel()
        panel.title = "导出剪贴板历史"
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "MacTool-Clipboard-\(Self.timestamp()).json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { [weak self, library] in
            guard let self else { return }
            do {
                try await library.writeArchiveAsync(to: url)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
                noticeMessage = "已导出到 \(url.lastPathComponent)"
            } catch {
                operationError = error.localizedDescription
            }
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
        Task { [weak self, library] in
            guard let self else { return }
            do {
                let archive = try ClipboardArchive.decode(try Data(contentsOf: url))
                let summary = try await library.importArchiveAsync(archive)
                reloadAsync()
                noticeMessage = summary.description
            } catch {
                operationError = error.localizedDescription
            }
        }
    }
}

#endif
