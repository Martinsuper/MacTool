#if MACTOOL_FEATURE_CLIPBOARD || MACTOOL_UI_TEST_HOST
import AppKit
import SwiftUI

struct ClipboardSettingsView: View {
    let pane: SettingsPaneID
    let controller: ClipboardController

    @AppStorage("ignoreEvents") private var pause = false
    @AppStorage("ignoreAllAppsExceptListed") private var allowlist = false
    @AppStorage("pasteByDefault") private var autoPaste = false
    @AppStorage("clipboardCheckInterval") private var interval = 0.5
    @AppStorage("mactool.clipboard.retention") private var retention = 30
    @AppStorage("historySize") private var limit = 200
    @AppStorage("clearOnQuit") private var clearOnQuit = false
    @AppStorage("clearSystemClipboard") private var clearSystemClipboard = false
    @AppStorage("popupPosition") private var popupPosition = "cursor"
    @AppStorage("mactool.clipboard.compactCount") private var compactCount = 25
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
                    Button("在 Finder 中查看数据库") { controller.revealFiles() }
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
            Button("打开数据库所在文件夹") { controller.revealFiles() }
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

#endif
