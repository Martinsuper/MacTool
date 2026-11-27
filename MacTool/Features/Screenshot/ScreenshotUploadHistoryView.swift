import AppKit
import SwiftUI

struct UploadHistoryView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var store: UploadHistoryStore
    private let onClose: (() -> Void)?

    @MainActor
    init(store: UploadHistoryStore = .shared, onClose: (() -> Void)? = nil) {
        _store = State(initialValue: store)
        self.onClose = onClose
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("上传历史").font(.headline)
                Spacer()
                if !store.records.isEmpty {
                    Button("清空", role: .destructive) { store.clear() }
                }
            }
            if store.records.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "tray").font(.largeTitle).foregroundStyle(.secondary)
                    Text("还没有上传记录").foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(store.records) { record in
                        row(record)
                            .contextMenu {
                                Button("删除记录", role: .destructive) { store.remove(record.id) }
                            }
                    }
                }
                .listStyle(.inset)
            }
            HStack {
                Text("最近 \(store.records.count) 条，最多保留 \(UploadHistory.limit) 条。")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("关闭") {
                    if let onClose { onClose() } else { dismiss() }
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(width: 560, height: 430)
    }

    private func row(_ record: UploadRecord) -> some View {
        HStack(spacing: 10) {
            Image(systemName: record.succeeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(record.succeeded ? .green : .orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(record.name).font(.callout).lineLimit(1)
                Text(metadata(record))
                    .font(.caption).foregroundStyle(.secondary)
                if record.succeeded {
                    Text(record.address).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).textSelection(.enabled)
                } else if let message = record.message {
                    Text(message).font(.caption).foregroundStyle(.red).lineLimit(2)
                }
            }
            Spacer(minLength: 4)
            if record.succeeded, let url = URL(string: record.address) {
                Button("复制") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(url.absoluteString, forType: .string)
                }
                .help("复制链接")
                Button("打开") { NSWorkspace.shared.open(url) }
                    .help("在浏览器中打开")
            }
        }
        .padding(.vertical, 2)
    }

    private static func size(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    private func metadata(_ record: UploadRecord) -> String {
        let date = record.date.formatted(date: .abbreviated, time: .shortened)
        return "\(record.provider.label) · \(date) · \(Self.size(record.bytes))"
    }
}
