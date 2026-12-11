#if MACTOOL_FEATURE_CLIPBOARD || MACTOOL_UI_TEST_HOST
import AppKit
import SwiftUI

struct ClipboardPanelView: View {
    let controller: ClipboardController

    @AppStorage("mactool.clipboard.compactCount") private var compactCount = 25
    @State private var query = ""
    @State private var kind: ClipEntry.Kind?
    @State private var selection = Set<String>()
    @State private var hoveredID: String?
    @FocusState private var searchFocused: Bool
    @State private var group: String?
    @State private var confirmingClear = false
    @State private var showingEdit = false
    @State private var editedText = ""
    @State private var newCollection = ""
    @State private var addingCollection = false

    private var matched: [ClipEntry] {
        let base = query.isEmpty ? controller.entries : (controller.searchResults ?? controller.entries)
        let rows = base.filter { entry in
            (kind == nil || entry.kind == kind) && (group == nil || controller.relations[group ?? ""]?.contains(entry.id) == true)
        }
        return controller.fullHistory ? rows : Array(rows.prefix(max(1, compactCount)))
    }

    private var candidates: [ClipPhraseCandidate] { ClipPhraseCandidate.matching(controller.phrases, query: query) }

    private var selectedHistoryCount: Int { matched.filter { selection.contains($0.id) }.count }

    private var current: ClipEntry? { matched.first(where: { selection.contains($0.id) }) }

    var body: some View {
        @Bindable var controller = controller
        VStack(alignment: .leading, spacing: 8) {
            if controller.fullHistory {
                HStack {
                    Button("返回最近记录") { controller.setFullHistory(false); group = nil; selection.removeAll() }
                        .accessibilityIdentifier("clipboard-back-to-recent")
                    Text("剪贴板历史").font(.headline)
                        .accessibilityIdentifier("clipboard-full-history-title")
                    Spacer()
                    Menu("操作") {
                        Button("合并复制所选文字") {
                            let values = matched.filter { selection.contains($0.id) && $0.kind == .text }.compactMap { entry in
                                if case let .text(text) = controller.preview(entry) { return text }
                                return nil as String?
                            }
                            controller.copyText(values.joined(separator: "\n"), shouldPaste: false)
                        }
                        .disabled(selectedHistoryCount < 2)
                        Button("批量粘贴所选（合并为一条）") { controller.pasteBatch(selection) }
                            .disabled(selectedHistoryCount < 2)
                        Button("按顺序依次粘贴所选") { controller.pasteSequence(selection) }
                            .disabled(selectedHistoryCount < 2)
                        Divider()
                        Button("创建集合…") { addingCollection = true }
                        Button("导出历史…") { controller.exportHistory() }
                        Button("导入历史…") { controller.importHistory() }
                        Button("清除未固定记录…", role: .destructive) { confirmingClear = true }
                        Button("设置…") { controller.openSettings() }
                    }
                    .accessibilityIdentifier("clipboard-history-actions")
                }
            }
            HStack {
                TextField("搜索历史或快捷短语", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .focused($searchFocused)
                    .accessibilityIdentifier(controller.fullHistory ? "clipboard-full-history-search" : "clipboard-search")
                    .onSubmit(copyFirstMatch)
                    .onKeyPress(.downArrow) { moveSelection(by: 1); return .handled }
                    .onKeyPress(.upArrow) { moveSelection(by: -1); return .handled }
                Picker("类型", selection: $kind) {
                    Text("全部").tag(nil as ClipEntry.Kind?)
                    ForEach(ClipEntry.Kind.allCases, id: \.self) { kind in
                        Text(kind.name).tag(Optional(kind))
                    }
                }
                .labelsHidden().frame(width: 82)
                .accessibilityIdentifier("clipboard-kind-filter")
            }
            if controller.fullHistory {
                HStack(alignment: .top, spacing: 8) {
                    VStack(alignment: .leading) {
                        Text("集合").font(.headline)
                        Button("全部记录") { group = nil }
                        ForEach(controller.collections) { collection in
                            Button(collection.name) { group = collection.id }
                        }
                    }
                    .frame(width: 112, alignment: .leading)
                    .accessibilityIdentifier("clipboard-collections")
                    historyList
                    previewPane
                }
            } else {
                HStack(alignment: .top, spacing: 12) {
                    historyList
                    previewPane
                }
                Button("打开完整历史") { controller.setFullHistory(true) }
                    .accessibilityIdentifier("clipboard-show-full-history")
            }
        }
        .padding(12)
        .task { searchFocused = true }
        .onExitCommand { controller.togglePopup() }
        .onChange(of: query) {
            selection.removeAll()
            hoveredID = nil
            controller.updateSearchAsync(query)
        }
        .onChange(of: kind) { selection.removeAll(); hoveredID = nil }
        .onChange(of: group) { selection.removeAll(); hoveredID = nil }
        .onChange(of: controller.fullHistory) { hoveredID = nil }
        .confirmationDialog("清除未固定且未加入集合的记录？", isPresented: $confirmingClear) {
            Button("清除", role: .destructive) { controller.clear(includePinned: false) }
        }
        .alert("建立集合", isPresented: $addingCollection) {
            TextField("集合名称", text: $newCollection)
            Button("保存") { controller.updateCollection(name: newCollection); newCollection = "" }
            Button("取消", role: .cancel) { newCollection = "" }
        }
        .sheet(isPresented: $showingEdit) {
            VStack(alignment: .leading) {
                Text("编辑后复制").font(.headline)
                TextEditor(text: $editedText).frame(minWidth: 380, minHeight: 180)
                HStack {
                    Button("取消") { showingEdit = false }
                    Spacer()
                    Button("复制") {
                        showingEdit = false
                        controller.copyText(editedText, shouldPaste: false)
                    }
                }
            }
            .padding(14)
        }
        .alert("剪贴板历史", isPresented: Binding(
            get: { controller.operationError != nil || controller.noticeMessage != nil },
            set: { if !$0 { controller.operationError = nil; controller.noticeMessage = nil } }
        )) {
            Button("确定", role: .cancel) {
                controller.operationError = nil
                controller.noticeMessage = nil
            }
        } message: {
            Text(controller.operationError ?? controller.noticeMessage ?? "")
        }
    }

    private var historyList: some View {
        List(selection: $selection) {
            ForEach(candidates) { candidate in
                HStack {
                    Image(systemName: "text.bubble").frame(width: 18)
                    Text(candidate.value).lineLimit(2)
                    Spacer()
                    Text(candidate.trigger).foregroundStyle(.secondary)
                }
                .tag(candidate.id)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("quick-phrase-result-\(candidate.index)")
                .contentShape(Rectangle())
                .background(ClipboardRowHover { hovering in updateHover(candidate.id, hovering: hovering) })
                .listRowBackground(hoveredID == candidate.id ? Color.accentColor.opacity(0.12) : Color.clear)
                .simultaneousGesture(TapGesture(count: controller.fullHistory ? 2 : 1).onEnded { controller.copyText(candidate.value) })
                .contextMenu {
                    Button("复制") { controller.copyText(candidate.value, shouldPaste: false) }
                    Button("粘贴到前一个应用") { controller.copyText(candidate.value, shouldPaste: true) }
                }
            }
            ForEach(matched) { entry in
                HStack {
                    Image(systemName: entry.kind.symbol).frame(width: 18)
                    Text(entry.title).lineLimit(1)
                    Spacer()
                    if entry.pinned { Image(systemName: "pin.fill").foregroundStyle(.secondary) }
                }
                .tag(entry.id)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("clipboard-entry-\(entry.id)")
                .contentShape(Rectangle())
                .background(ClipboardRowHover { hovering in updateHover(entry.id, hovering: hovering) })
                .listRowBackground(hoveredID == entry.id ? Color.accentColor.opacity(0.12) : Color.clear)
                .simultaneousGesture(TapGesture(count: controller.fullHistory ? 2 : 1).onEnded { controller.copy(entry) })
                .contextMenu {
                    Button("复制") { controller.copy(entry, shouldPaste: false) }
                    Button("粘贴到前一个应用") { controller.copy(entry, shouldPaste: true) }
                    if entry.kind == .text {
                        Button("以纯文本复制") { controller.copy(entry, plainText: true, shouldPaste: false) }
                        Button("编辑后复制…") {
                            if case let .text(value) = controller.preview(entry) {
                                editedText = value
                                showingEdit = true
                            }
                        }
                        Menu("文本转换") {
                            transform("大写", entry: entry) { $0.uppercased() }
                            transform("小写", entry: entry) { $0.lowercased() }
                            transform("移除首尾空白", entry: entry) { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        }
                    }
                    Button(entry.pinned ? "取消固定" : "固定") { controller.pin(entry) }
                    if !controller.collections.isEmpty {
                        Menu("加入或移出集合") {
                            ForEach(controller.collections) { collection in
                                let belongs = controller.relations[collection.id]?.contains(entry.id) == true
                                Button { controller.toggleMembership(entry, collection) } label: {
                                    Label(collection.name, systemImage: belongs ? "checkmark" : "folder")
                                }
                            }
                        }
                    }
                    Button("删除记录", role: .destructive) { controller.delete(entry) }
                }
            }
        }
        .accessibilityIdentifier("clipboard-history-list")
        .frame(minWidth: 220, maxWidth: .infinity, maxHeight: .infinity)
        .onKeyPress(.return) { copyFirstMatch(); return .handled }
        .onKeyPress(.downArrow) { moveSelection(by: 1); return .handled }
        .onKeyPress(.upArrow) { moveSelection(by: -1); return .handled }
        .overlay {
            if matched.isEmpty && candidates.isEmpty { Text("没有匹配的剪贴板记录").foregroundStyle(.secondary).allowsHitTesting(false) }
        }
    }

    @ViewBuilder
    private func transform(_ title: String, entry: ClipEntry, conversion: @escaping (String) -> String) -> some View {
        Button(title) {
            if case let .text(value) = controller.preview(entry) { controller.copyText(conversion(value), shouldPaste: false) }
        }
    }

    @ViewBuilder
    private var previewPane: some View {
        let ids = candidates.map(\.id) + matched.map(\.id)
        let activeID = hoveredID.flatMap { ids.contains($0) ? $0 : nil }
            ?? ids.first(where: { selection.contains($0) }) ?? ids.first
        VStack(alignment: .leading, spacing: 8) {
            Text("预览").font(.headline).foregroundStyle(.secondary)
            if let entry = matched.first(where: { $0.id == activeID }) {
                ClipboardEntryPreview(controller: controller, entry: entry)
            } else if let candidate = candidates.first(where: { $0.id == activeID }) {
                ScrollView {
                    Text(candidate.value).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
                Button("复制") { controller.copyText(candidate.value, shouldPaste: false) }
            } else {
                Text("悬停或选择记录以预览内容").foregroundStyle(.secondary)
            }
        }
        .frame(width: 240, alignment: .leading)
        .frame(maxHeight: .infinity, alignment: .top)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("clipboard-preview")
    }

    private func updateHover(_ id: String, hovering: Bool) {
        if hovering {
            hoveredID = id
            // Hover only changes the active preview. Mutating List's selection here
            // makes AppKit scroll the selected row into view during wheel scrolling.
        } else if controller.fullHistory, hoveredID == id {
            hoveredID = nil
        }
    }

    private func moveSelection(by offset: Int) {
        let ids = candidates.map(\.id) + matched.map(\.id)
        guard !ids.isEmpty else { return }
        let currentIndex = hoveredID.flatMap { ids.firstIndex(of: $0) }
            ?? ids.firstIndex(where: { selection.contains($0) }) ?? (offset > 0 ? -1 : ids.count)
        hoveredID = nil
        selection = [ids[min(max(0, currentIndex + offset), ids.count - 1)]]
    }

    private func copyFirstMatch() {
        if !controller.fullHistory, let hoveredID {
            if let entry = matched.first(where: { $0.id == hoveredID }) { controller.copy(entry); return }
            if let candidate = candidates.first(where: { $0.id == hoveredID }) { controller.copyText(candidate.value); return }
        }
        if let candidate = candidates.first(where: { selection.contains($0.id) }) {
            controller.copyText(candidate.value)
        } else if let current { controller.copy(current) }
        else if let candidate = candidates.first { controller.copyText(candidate.value) }
        else if let first = matched.first { controller.copy(first) }
    }
}

#endif
