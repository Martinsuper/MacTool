#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
import AppKit
import SwiftUI

struct UploadHistoryView: View {
    @Environment(\.dismiss) private var dismiss
    private let injected: UploadHistory?
    private let onClose: (() -> Void)?

    init(history: UploadHistory? = nil, onClose: (() -> Void)? = nil) {
        self.injected = history
        self.onClose = onClose
    }

    private var history: UploadHistory { injected ?? .shared }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("上传历史").font(.headline)
                Spacer()
                if !history.records.isEmpty {
                    Button("清空", role: .destructive) { history.clear() }
                }
            }
            if let lastError = history.lastError {
                Text(lastError).font(.caption).foregroundStyle(.red)
            }
            if history.records.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "tray").font(.largeTitle).foregroundStyle(.secondary)
                    Text("还没有上传记录").foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(history.records) { record in
                        UploadHistoryRow(record: record)
                            .contextMenu {
                                Button("删除记录", role: .destructive) { history.remove(record.id) }
                            }
                    }
                }
                .listStyle(.inset)
            }
            HStack {
                Text("最近 \(history.records.count) 条，最多保留 \(UploadHistory.limit) 条。")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("关闭") {
                    if let onClose { onClose() } else { dismiss() }
                }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("upload-history-close")
            }
        }
        .padding(16)
        .frame(width: 560, height: 430)
    }
}

struct UploadHistoryRow: View {
    let record: UploadRecord

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            VStack(alignment: .leading, spacing: 2) {
                Text(record.fileName).font(.callout).lineLimit(1)
                Text(metadata).font(.caption).foregroundStyle(.secondary)
                Text(record.url).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).textSelection(.enabled)
            }
            Spacer(minLength: 4)
            if let url = URL(string: record.url) {
                Button("复制") {
                    ClipboardManager.copyToClipboard(text: url.absoluteString, skipHistory: true)
                }
                .help("复制链接")
                Button("打开") { NSWorkspace.shared.open(url) }
                    .help("在浏览器中打开")
            }
        }
        .padding(.vertical, 2)
        .accessibilityIdentifier("upload-history-row")
    }

    private var metadata: String {
        let date = record.createdAt.formatted(date: .abbreviated, time: .shortened)
        let size = ByteCountFormatter.string(fromByteCount: Int64(record.byteCount), countStyle: .file)
        return "\(record.providerLabel) · \(date) · \(size)"
    }
}

/// Compact history block embedded in the screenshot settings page.
struct UploadHistorySettingsView: View {
    let history: UploadHistory

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let lastError = history.lastError {
                Text(lastError).font(.caption).foregroundStyle(.red)
            }
            if history.records.isEmpty {
                Text("还没有上传记录").foregroundStyle(.secondary)
            } else {
                ForEach(history.recent) { record in
                    UploadHistoryRow(record: record)
                }
                if history.records.count > UploadHistory.recentLimit {
                    Text("另有 \(history.records.count - UploadHistory.recentLimit) 条记录")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Button("清空历史", role: .destructive) { history.clear() }
            }
        }
    }
}

#endif
