import AppKit
import SwiftUI

struct ClipboardPanelView: View {
    let controller: ClipboardController

    @AppStorage("mactool.clipboard.compactCount") private var compactCount = 25
    @State private var query = ""
    @State private var kind: ClipEntry.Kind?
    @State private var selection = Set<String>()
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
                }
            }
            HStack {
                TextField("搜索历史或快捷短语", text: $query)
                    .textFieldStyle(.roundedBorder)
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
                    if let current { preview(current) }
                }
            } else {
                historyList
                Button("打开完整历史") { controller.setFullHistory(true) }
                    .accessibilityIdentifier("clipboard-show-full-history")
            }
        }
        .padding(12)
        .onExitCommand { controller.togglePopup() }
        .onChange(of: query) {
            selection.removeAll()
            controller.updateSearch(query)
        }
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
                .accessibilityIdentifier("quick-phrase-result-\(candidate.index)")
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { controller.copyText(candidate.value) }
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
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { controller.copy(entry) }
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
        .onKeyPress(.return) { copyFirstMatch(); return .handled }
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
    private func preview(_ entry: ClipEntry) -> some View {
        VStack(alignment: .leading) {
            switch controller.preview(entry) {
            case let .image(image):
                Image(nsImage: image).resizable().scaledToFit()
            case let .text(text):
                ScrollView { Text(text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
            }
            Button("复制") { controller.copy(entry, shouldPaste: false) }
        }
        .frame(width: 200)
    }

    private func moveSelection(by offset: Int) {
        let ids = candidates.map(\.id) + matched.map(\.id)
        guard !ids.isEmpty else { return }
        let currentIndex = ids.firstIndex(where: { selection.contains($0) }) ?? (offset > 0 ? -1 : ids.count)
        selection = [ids[min(max(0, currentIndex + offset), ids.count - 1)]]
    }

    private func copyFirstMatch() {
        if let candidate = candidates.first(where: { selection.contains($0.id) }) {
            controller.copyText(candidate.value)
        } else if let current { controller.copy(current) }
        else if let candidate = candidates.first { controller.copyText(candidate.value) }
        else if let first = matched.first { controller.copy(first) }
    }
}

struct ClipboardSettingsView: View {
    let pane: SettingsPaneID
    let controller: ClipboardController

    @AppStorage("ignoreEvents") private var pause = false
    @AppStorage("ignoreAllAppsExceptListed") private var allowlist = false
    @AppStorage("pasteByDefault") private var autoPaste = false
    @AppStorage("clipboardCheckInterval") private var interval = 0.5
    @AppStorage("mactool.clipboard.retention") private var retention = 0
    @AppStorage("historySize") private var limit = 200
    @AppStorage("clearOnQuit") private var clearOnQuit = false
    @AppStorage("clearSystemClipboard") private var clearSystemClipboard = false
    @AppStorage("popupPosition") private var popupPosition = "cursor"
    @AppStorage("mactool.clipboard.compactCount") private var compactCount = 25
    @AppStorage("mactool.clipboard.backupIntervalHours") private var backupHours = 24
    @AppStorage("mactool.clipboard.backupRetention") private var backupRetention = 7
    @AppStorage("mactool.clipboard.pasteSequenceInterval") private var sequenceGap = 0.6

    @State private var ruleText: [String: String] = [:]
    @State private var existingTypeSelection = Set(["text", "image", "file"])
    @State private var phraseDraft: ClipPhrase?
    @State private var addCollection = false
    @State private var collectionName = ""
    @State private var confirmClear = false

    var body: some View {
        @Bindable var controller = controller
        Group {
            if let error = controller.recoveryError {
                MTSettingsSection("剪贴板历史暂时不可用") {
                    Label(error, systemImage: "externaldrive.badge.exclamationmark")
                    Button("在 Finder 中查看数据库与备份") { controller.revealFiles() }
                }
            } else {
                switch pane {
                case .clipboardGeneral: general
                case .clipboardStorage: storage
                case .clipboardRules: rules
                case .clipboardPins: pins
                case .clipboardQuickPhrases: phrases
                case .clipboardAppearance: appearance
                default: EmptyView()
                }
            }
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

    @ViewBuilder
    private var general: some View {
        MTSettingsSection("剪贴板历史") {
            HotkeyRecorder(name: .clipboardHistory)
            Toggle("暂停记录剪贴板", isOn: $pause)
            Toggle("选择记录后粘贴到前一个应用", isOn: $autoPaste)
            Stepper("依次粘贴间隔 \(sequenceGap.formatted(.number.precision(.fractionLength(1)))) 秒",
                    value: $sequenceGap, in: 0.1...5, step: 0.1)
        }
        MTSettingsSection("检查频率", footer: "复制后会自动短时加速检查，长时间空闲则回到该间隔。") {
            Stepper("空闲时每 \(interval.formatted(.number.precision(.fractionLength(0...2)))) 秒检查一次", value: $interval, in: 0.1...10, step: 0.05)
                .onChange(of: interval) { controller.refreshTimer() }
        }
    }

    @ViewBuilder
    private var storage: some View {
        MTSettingsSection("本地历史") {
            ForEach(ClipEntry.Kind.allCases, id: \.self) { kind in
                Toggle("保留\(kind.name)", isOn: Binding(
                    get: { existingTypeSelection.contains(kind.rawValue) },
                    set: { enabled in
                        if enabled { existingTypeSelection.insert(kind.rawValue) } else { existingTypeSelection.remove(kind.rawValue) }
                        UserDefaults.standard.set(existingTypeSelection.sorted(), forKey: "mactool.clipboard.types")
                    }
                ))
            }
            Stepper("最近记录上限 \(limit) 条", value: $limit, in: 1...5000)
                .onChange(of: limit) { controller.applyRetention() }
            Stepper(retention == 0 ? "按容量保留" : "保留 \(retention) 天", value: $retention, in: 0...365)
                .onChange(of: retention) { controller.applyRetention() }
            LabeledContent("数据库大小", value: controller.fileSize)
            Button("打开数据库和备份所在文件夹") { controller.revealFiles() }
        }
        .onAppear {
            existingTypeSelection = Set(UserDefaults.standard.stringArray(forKey: "mactool.clipboard.types") ?? ["text", "image", "file"])
        }
        MTSettingsSection("清理") {
            Toggle("退出时清理未固定历史", isOn: $clearOnQuit)
            Toggle("清理时同时清空系统剪贴板", isOn: $clearSystemClipboard)
            Button("清空历史…", role: .destructive) { confirmClear = true }
        }
        .confirmationDialog("请选择要删除的记录", isPresented: $confirmClear) {
            Button("清除未固定记录", role: .destructive) { controller.clear(includePinned: false) }
            Button("清除全部记录", role: .destructive) { controller.clear(includePinned: true) }
        }
        MTSettingsSection("导入导出", footer: "导出文件包含历史、固定项、集合与快捷短语，重新导入可完整还原。") {
            HStack {
                Button("导出历史…") { controller.exportHistory() }
                Button("导入历史…") { controller.importHistory() }
            }
        }
        MTSettingsSection("定时备份", footer: "自动备份保存在数据库同目录的「Clipboard Backups」文件夹，超出保留份数的旧备份会被删除。") {
            Stepper(backupHours == 0 ? "自动备份已关闭" : "每 \(backupHours) 小时自动备份", value: $backupHours, in: 0...168, step: backupHours >= 24 ? 24 : 1)
            Stepper("保留最近 \(backupRetention) 份", value: $backupRetention, in: 1...30)
            LabeledContent("上次备份", value: controller.lastBackupDescription)
            Button("立即备份") { controller.performBackup() }
        }
    }

    private var rules: some View {
        MTSettingsSection("应用和内容排除规则", footer: "每行一项。剪贴板中的机密项、临时项会自动略过。") {
            Toggle("仅记录列表中的应用", isOn: $allowlist)
            ruleField("应用的包标识", key: "ignoredApps")
            ruleField("忽略的剪贴板类型标识", key: "ignoredPasteboardTypes")
            ruleField("排除文本的正则表达式", key: "ignoreRegexp")
        }
    }

    private func ruleField(_ label: String, key: String) -> some View {
        TextField(label, text: Binding(
            get: { ruleText[key] ?? (UserDefaults.standard.stringArray(forKey: key) ?? []).joined(separator: "\n") },
            set: { value in
                ruleText[key] = value
                let entries = value.split(whereSeparator: \.isNewline)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                UserDefaults.standard.set(entries, forKey: key)
            }
        ), axis: .vertical)
        .lineLimit(2...5)
    }

    @ViewBuilder
    private var pins: some View {
        MTSettingsSection("已固定") {
            if !controller.entries.contains(where: \.pinned) { Text("暂无固定项").foregroundStyle(.secondary) }
            ForEach(controller.entries.filter(\.pinned)) { entry in
                LabeledContent(entry.title) { Button("取消固定") { controller.pin(entry) } }
            }
        }
        MTSettingsSection("集合") {
            ForEach(controller.collections) { collection in
                LabeledContent(collection.name) {
                    Button("删除集合", role: .destructive) { controller.deleteCollection(collection) }
                }
            }
            Button("创建集合…") { addCollection = true }
        }
        .alert("建立集合", isPresented: $addCollection) {
            TextField("集合名称", text: $collectionName)
            Button("保存") { controller.updateCollection(name: collectionName); collectionName = "" }
            Button("取消", role: .cancel) { collectionName = "" }
        }
    }

    private var phrases: some View {
        MTSettingsSection("快捷短语", footer: "在剪贴板面板中搜索触发词，再选择要复制的内容。") {
            Text("\(controller.phrases.count) 条")
                .accessibilityIdentifier("quick-phrase-count")
                .accessibilityValue("\(controller.phrases.count) 条")
            ForEach(controller.phrases) { phrase in
                HStack {
                    Text(phrase.trigger)
                    Spacer()
                    Button("编辑…") { phraseDraft = phrase }
                        .accessibilityIdentifier("quick-phrase-edit-\(phrase.trigger)")
                    Button("删除", role: .destructive) { controller.deletePhrase(phrase) }
                        .accessibilityIdentifier("quick-phrase-delete-\(phrase.trigger)")
                }
            }
            Button("添加快捷短语…") { phraseDraft = ClipPhrase(id: UUID().uuidString, trigger: "", values: [""]) }
                .accessibilityIdentifier("quick-phrase-add")
        }
        .sheet(item: $phraseDraft) { draft in
            PhraseEditor(phrase: draft) { value in
                if controller.savePhrase(value) { phraseDraft = nil; return nil }
                let error = controller.operationError ?? "快捷短语保存失败"
                controller.operationError = nil
                return error
            }
        }
    }

    private var appearance: some View {
        MTSettingsSection("面板") {
            Picker("唤出位置", selection: $popupPosition) {
                Text("指针附近").tag("cursor")
                Text("屏幕中央").tag("center")
            }
            Stepper("紧凑面板显示 \(compactCount) 条", value: $compactCount, in: 5...80)
        }
    }
}

private struct PhraseEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var phrase: ClipPhrase
    let save: (ClipPhrase) -> String?
    @State private var saveError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("快捷短语").font(.headline)
            TextField("触发词", text: $phrase.trigger).accessibilityIdentifier("quick-phrase-trigger")
            ForEach(phrase.values.indices, id: \.self) { index in
                TextField("候选内容", text: $phrase.values[index], axis: .vertical)
                    .accessibilityIdentifier("quick-phrase-candidate-\(index)")
            }
            Button("增加候选项") { phrase.values.append("") }
                .accessibilityIdentifier("quick-phrase-add-candidate")
            if let saveError {
                Text(saveError).foregroundStyle(.red)
                    .accessibilityIdentifier("quick-phrase-error")
            }
            HStack {
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("保存") {
                    saveError = save(phrase)
                }
                .disabled(phrase.trigger.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                          || phrase.values.allSatisfy { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
                .accessibilityIdentifier("quick-phrase-save")
            }
        }
        .padding(20).frame(width: 420)
    }
}
