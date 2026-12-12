import AppKit
import Foundation
import SwiftUI

/// 备注编辑面（从 PassVaultRootView 主体拆出，见 +Banner/+SyncSettings 同惯例）：
/// 详情「备注」页签就地编辑 + 长文展开大编辑器（源码/预览分栏），与元数据弹框分离。
extension PassVaultRootView {
    /// 进入备注就地编辑：草稿与基准同为当前库内原文；切条目时由 onChange(detail.id) 作废草稿。
    func beginEditingNotes(_ detail: ItemDetailDTO) {
        notesBase = detail.notes
        notesDraft = detail.notes ?? ""
    }

    /// 非可选草稿绑定：仅在 notesDraft != nil（编辑态）时取值写入。
    func notesDraftBinding() -> Binding<String> {
        Binding(
            get: { notesDraft ?? "" },
            set: { notesDraft = $0 })
    }

    /// 编辑中库内原文被其他来源（同步等）改写：保存将以本草稿覆盖，需显式警示。
    var notesConflict: Bool {
        notesDraft != nil && viewModel.detail?.notes != notesBase
    }

    func saveNotesDraft() {
        guard let draft = notesDraft else { return }
        Task {
            if await viewModel.updateNotes(draft) {
                notesDraft = nil
                notesBase = nil
            }
        }
    }

    /// 备注就地编辑器：源码全宽编辑，工具栏含保存/取消/字数/展开大编辑器；预览在大编辑器中分栏看。
    @ViewBuilder
    var notesInlineEditor: some View {
        let draft = notesDraft ?? ""
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button("保存备注") { saveNotesDraft() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(viewModel.busy || draft == (notesBase ?? ""))
                Button("取消") {
                    notesDraft = nil
                    notesBase = nil
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(viewModel.busy)
                Spacer()
                if notesConflict {
                    Label("其他来源已更新此备注，保存将覆盖最新内容", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                Text("\(draft.count) 字")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button {
                    showingNotesEditor = true
                } label: {
                    Label("展开编辑", systemImage: "arrow.up.left.and.arrow.down.right")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(viewModel.busy)
                .help("打开大编辑器：源码与实时预览分栏，适合长备注")
            }
            TextEditor(text: notesDraftBinding())
                .font(.system(size: 12.5, design: .monospaced))
                .frame(height: 400)
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color(nsColor: .separatorColor), lineWidth: 1))
            Text("支持 Markdown：## 标题、- 列表、`代码`、表格、[链接](url)。长备注点「展开编辑」分栏预览。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - 备注大编辑器 Sheet（源码/预览分栏，与就地草稿共用同一绑定）

struct PassVaultNotesEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    let viewModel: PassVaultViewModel
    let title: String
    @Binding var draft: String
    let onSaved: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("编辑备注")
                        .font(.title3)
                        .fontWeight(.semibold)
                    Text(title)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Text("\(draft.count) 字")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HSplitView {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Markdown 源码")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextEditor(text: $draft)
                        .font(.system(size: 12.5, design: .monospaced))
                        .frame(minWidth: 380, maxHeight: .infinity)
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(Color(nsColor: .separatorColor), lineWidth: 1))
                }
                .padding(.trailing, 6)
                VStack(alignment: .leading, spacing: 6) {
                    Text("实时预览")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ScrollView {
                        PassVaultMarkdownView(draft)
                            .padding(12)
                    }
                    .frame(minWidth: 300, maxHeight: .infinity)
                    .background(Color(nsColor: .textBackgroundColor),
                                in: RoundedRectangle(cornerRadius: 8))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 0.5))
                }
                .padding(.leading, 6)
            }
            .frame(maxHeight: .infinity)

            HStack(spacing: 8) {
                Text("支持 Markdown：## 标题、- 列表、`代码`、表格、[链接](url)。留空保存将清空备注。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("取消") { dismiss() }
                    .buttonStyle(.bordered)
                Button("保存备注") {
                    let snapshot = draft
                    Task {
                        if await viewModel.updateNotes(snapshot) {
                            onSaved()
                            dismiss()
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(viewModel.busy)
            }
        }
        .padding(20)
        .frame(width: 920, height: 640)
    }
}
