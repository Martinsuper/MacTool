#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
import AppKit
import SwiftUI
import Translation
import UniformTypeIdentifiers

/// 云端外发首次确认：每个服务确认一次后记住（UserDefaults），未确认的选择会被回退。
private enum NetworkEgressConfirmation {
    static func isConfirmed(_ key: String) -> Bool {
        UserDefaults.standard.bool(forKey: "mactool.networkEgressConfirmed.\(key)")
    }

    static func markConfirmed(_ key: String) {
        UserDefaults.standard.set(true, forKey: "mactool.networkEgressConfirmed.\(key)")
    }
}

struct ScreenshotSettingsView: View {
    @AppStorage("screenshot.savePNGToDesktop") private var saveToDesktop = false
    @AppStorage("ocr.provider") private var ocr = ScreenshotOCR.apple
    @State private var editing: ProviderForm?
    @State private var pendingOCR: ScreenshotOCR?
    @State private var permissions = AppPermissions.shared

    var body: some View {
        MTSettingsSection("截图快捷键") {
            HotkeyRecorder(name: .screenshotCapture)
            Text("拖动截取区域，点击截取窗口，按 Esc 取消。").foregroundStyle(.secondary)
            if !permissions.screenRecording {
                Button("打开屏幕录制设置…") { permissions.requestScreenRecording() }
            }
        }
        MTSettingsSection("保存") {
            Toggle("复制完成时同时保存 PNG 到桌面", isOn: $saveToDesktop)
        }
        MTSettingsSection("文字识别", footer: "Apple Vision 在本机识别。选择云端服务时，点击识别会将图片发送到该服务。") {
            Picker("识别服务", selection: $ocr) {
                ForEach(ScreenshotOCR.allCases) { Text($0.label).tag($0) }
            }
            if ocr != .apple { Button("配置 \(ocr.label)…") { editing = .ocr(ocr) } }
        }
        .onChange(of: ocr) { _, newValue in
            if newValue != .apple,
               !NetworkEgressConfirmation.isConfirmed("ocr.\(newValue.rawValue)") {
                pendingOCR = newValue
            }
        }
        .confirmationDialog(
            "将截图图片发送到云端识别？",
            isPresented: Binding(
                get: { pendingOCR != nil },
                set: { if !$0 { pendingOCR = nil } }),
            presenting: pendingOCR
        ) { kind in
            Button("仍要使用 \(kind.label)") {
                NetworkEgressConfirmation.markConfirmed("ocr.\(kind.rawValue)")
                pendingOCR = nil
            }
            Button("取消", role: .cancel) {
                pendingOCR = nil
                ocr = .apple
            }
        } message: { kind in
            Text("之后每次文字识别都会把截图图片发送到 \(kind.label)。图片可能包含聊天、文档或密码页面，请确认该服务可信。")
        }
        MTSettingsSection("翻译", footer: "使用配置的网络翻译服务时，选中的文本会发送到该服务。") {
            ForEach(ScreenshotTranslation.allCases.filter { $0 != .apple }) { provider in
                LabeledContent(provider.label) {
                    Button(provider.enabled ? "已启用 · 设置…" : "配置…") { editing = .translation(provider) }
                }
            }
        }
        MTSettingsSection("图片与文件上传", footer: "仅在选择上传动作后发送数据。上传凭据存放在 macOS 钥匙串。") {
            ForEach(ScreenshotUpload.allCases) { provider in
                LabeledContent(provider.label) {
                    Button(provider.isEnabled ? "已启用 · 设置…" : "配置…") { editing = .upload(provider) }
                }
            }
        }
        MTSettingsSection("上传历史", footer: "上传成功后自动记录最近 \(UploadHistory.limit) 条链接。") {
            UploadHistorySettingsView(history: .shared)
        }
        .sheet(item: $editing) { value in ProviderFormView(provider: value) }
        .onAppear { permissions.refresh() }
    }
}

private enum ProviderForm: Identifiable {
    case ocr(ScreenshotOCR), translation(ScreenshotTranslation), upload(ScreenshotUpload)

    var id: String { settings.key }
    var title: String {
        switch self {
        case let .ocr(provider): provider.label
        case let .translation(provider): provider.label
        case let .upload(provider): provider.label
        }
    }

    var settings: SecureProviderSettings {
        switch self {
        case let .ocr(provider): provider.settings
        case let .translation(provider): provider.settings
        case let .upload(provider): provider.settings
        }
    }

    var enabledKey: String? {
        switch self {
        case .ocr: nil
        case let .translation(provider): "translation.\(provider.rawValue).enabled"
        case let .upload(provider): "uploader.\(provider.rawValue).enabled"
        }
    }

    var fields: [ScreenshotUpload.Field] {
        let key = ScreenshotUpload.Field(id: "apiKey", label: "API Key", secret: true, required: false)
        let endpoint = ScreenshotUpload.Field(id: "endpoint", label: "接口地址", secret: false, required: false)
        let model = ScreenshotUpload.Field(id: "model", label: "模型", secret: false, required: false)
        return switch self {
        case let .ocr(provider):
            switch provider {
            case .apple: []
            case .openAICompatible, .ollama: [endpoint, model, key]
            case .baidu: [key, .init(id: "secretKey", label: "Secret Key", secret: true)]
            case .tencent: [key, .init(id: "secretKey", label: "Secret Key", secret: true),
                            .init(id: "region", label: "地域", secret: false, required: false)]
            case .azure: [endpoint, key]
            case .google, .ocrSpace: [key]
            }
        case let .translation(provider):
            switch provider {
            case .apple: []
            case .deepl, .deeplx: [endpoint, key]
            default: [endpoint, model, key]
            }
        case let .upload(provider): provider.fields
        }
    }

    func defaultValue(for field: String) -> String {
        switch self {
        case let .ocr(provider):
            return field == "endpoint" ? provider.defaultAddress : (field == "region" ? "ap-guangzhou" : "")
        case let .translation(provider):
            return field == "endpoint" ? provider.defaultAddress : (field == "model" ? provider.defaultModel : "")
        case .upload: return ""
        }
    }
}

private struct ProviderFormView: View {
    let provider: ProviderForm
    @Environment(\.dismiss) private var dismiss
    @State private var values: [String: String] = [:]
    @State private var enabled = false
    @State private var problem: String?
    @State private var cannotRead = false
    @State private var showEgressConfirm = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(provider.title).font(.headline)
            if provider.enabledKey != nil { Toggle("启用服务", isOn: $enabled) }
            ForEach(provider.fields) { field in
                let binding = Binding(
                    get: { values[field.id, default: ""] },
                    set: { values[field.id] = $0 }
                )
                LabeledContent(field.label) {
                    if field.secret {
                        SecureField(field.label, text: binding).labelsHidden()
                    } else {
                        TextField(provider.defaultValue(for: field.id), text: binding)
                            .accessibilityLabel(field.label)
                    }
                }
            }
            if let problem { Label(problem, systemImage: "exclamationmark.circle").foregroundStyle(.red) }
            HStack {
                Button("清除配置", role: .destructive) { clear() }.disabled(cannotRead)
                Spacer()
                Button("取消") { dismiss() }
                Button("保存") { save() }.disabled(cannotRead).keyboardShortcut(.defaultAction)
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(18).frame(width: 460)
        .onAppear { load() }
        .confirmationDialog(
            egressConfirmTitle, isPresented: $showEgressConfirm) {
            Button("仍要启用") {
                if let key = egressConfirmKey {
                    NetworkEgressConfirmation.markConfirmed(key)
                }
                performSave()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(egressConfirmMessage)
        }
    }

    /// 首次启用云端翻译/上传服务需确认数据外发（OCR 在服务选择处确认）。
    private var egressConfirmKey: String? {
        switch provider {
        case .ocr: nil
        case let .translation(kind):
            enabled && kind != .apple ? "translation.\(kind.rawValue)" : nil
        case let .upload(kind):
            enabled ? "upload.\(kind.rawValue)" : nil
        }
    }

    private var egressConfirmTitle: String {
        switch provider {
        case .ocr: ""
        case .translation: "将文本发送到云端翻译？"
        case .upload: "将图片上传到云存储？"
        }
    }

    private var egressConfirmMessage: String {
        switch provider {
        case .ocr: return ""
        case let .translation(kind):
            let base = "之后选中文本会发送到 \(kind.label) 进行翻译。"
            return kind == .deeplx
                ? base + "注意：DeepLX 默认端点会把 API Key 放在请求 URL 中，该 Key 将出现在该服务端的请求日志里。"
                : base
        case let .upload(kind):
            return "图片或文件会上传到 \(kind.label) 并生成访问链接；链接是否公开取决于该存储桶的权限设置。"
        }
    }

    private func load() {
        do {
            let existing = try provider.settings.load()
            values = existing ?? [:]
            for field in provider.fields where values[field.id] == nil {
                values[field.id] = provider.defaultValue(for: field.id)
            }
            if let key = provider.enabledKey {
                enabled = UserDefaults.standard.object(forKey: key) as? Bool ?? (existing != nil)
            }
        } catch {
            problem = error.localizedDescription
            cannotRead = true
        }
    }

    private func save() {
        if let key = egressConfirmKey, !NetworkEgressConfirmation.isConfirmed(key) {
            showEgressConfirm = true
            return
        }
        performSave()
    }

    private func performSave() {
        do {
            let fields = values.mapValues { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            try provider.settings.save(fields)
            if let key = provider.enabledKey { UserDefaults.standard.set(enabled, forKey: key) }
            dismiss()
        } catch {
            problem = error.localizedDescription
        }
    }

    private func clear() {
        do {
            try provider.settings.clear()
            if let key = provider.enabledKey { UserDefaults.standard.set(false, forKey: key) }
            dismiss()
        } catch {
            problem = error.localizedDescription
        }
    }
}

struct ScreenshotResultView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var document: OCRResultModel
    @State private var provider = ScreenshotTranslation.allCases.first(where: \.enabled)
    @AppStorage("mactool.screenshot.translationLanguage") private var language = "zh-Hans"
    @AppStorage(SearchEngine.defaultsKey) private var engine = SearchEngine.bing
    @State private var translation = ""
    @State private var error: String?
    @State private var translateTask: Task<Void, Never>?

    private var busy: Bool { document.state == .translating }

    private let languages = [
        ("zh-Hans", "简体中文"), ("zh-Hant", "繁體中文"), ("en", "English"),
        ("ja", "日本語"), ("ko", "한국어"), ("fr", "Français"), ("de", "Deutsch"), ("es", "Español")
    ]

    init(text: String) {
        _document = State(initialValue: OCRResultModel(text))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("识别结果").font(.headline)
                if document.isWrittenBack {
                    Label("已回写译文", systemImage: "arrow.down.doc")
                        .font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("ocr-written-back")
                }
                Spacer()
                Button("搜索") { document.search(engine: engine) }
                    .help("在 \(engine.label) 中搜索识别内容")
                    .disabled(ScreenshotSearch.query(for: document.displayed).isEmpty)
                    .accessibilityIdentifier("ocr-search")
                Menu {
                    ForEach(SearchEngine.allCases) { item in
                        Button("在 \(item.label) 搜索") {
                            engine = item
                            document.search(engine: item)
                        }
                    }
                } label: {
                    Image(systemName: "chevron.down")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("选择搜索网站")
            }
            ScrollView {
                Text(document.displayed)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("ocr-result-text")
            }
            if document.isWrittenBack {
                Button("恢复原文") { document.revertToOriginal() }
                    .buttonStyle(.link)
                    .accessibilityIdentifier("ocr-revert")
            }
            if AppRuntime.isRunningUITest {
                // UI smoke: deterministic translation without a network provider.
                Divider()
                Button("开始翻译") { sendTranslation() }
                    .disabled(busy)
                    .accessibilityIdentifier("ocr-translate")
            } else if ScreenshotTranslation.allCases.contains(where: \.enabled) {
                Divider()
                HStack {
                    Picker("翻译服务", selection: $provider) {
                        ForEach(ScreenshotTranslation.allCases.filter(\.enabled)) { item in
                            Text(item.label).tag(Optional(item))
                        }
                    }
                    Picker("目标语言", selection: $language) {
                        ForEach(languages, id: \.0) { Text($0.1).tag($0.0) }
                    }
                    if provider == .apple {
                        if #available(macOS 15, *) {
                            AppleScreenshotTranslator(text: document.original, language: language,
                                                      translation: $translation, error: $error)
                        }
                    } else {
                        Button("开始翻译") { sendTranslation() }.disabled(busy || provider == nil)
                    }
                }
                if busy { ProgressView().controlSize(.small) }
                if let error { Text(error).foregroundStyle(.red) }
            }
            if !translation.isEmpty {
                ScrollView {
                    Text(translation).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 130)
                HStack {
                    Button("回写译文") { document.writeBackTranslation(translation) }
                        .help("用译文替换识别结果，可随时恢复原文")
                        .accessibilityIdentifier("ocr-write-back")
                    Button("复制译文") { copy(translation) }
                }
            }
            HStack {
                Button(document.isWrittenBack ? "复制当前文字" : "复制原文") { document.copyDisplayed() }
                    .accessibilityIdentifier("ocr-copy")
                if document.isWrittenBack { Button("复制原文") { copy(document.original) } }
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("ocr-close")
            }
        }
        .padding(16).frame(width: 620, height: 470)
        .onDisappear { translateTask?.cancel() }
        .onChange(of: provider) {
            translateTask?.cancel()
            translation = ""
            error = nil
            document.clearTranslation()
        }
    }

    private func sendTranslation() {
        if AppRuntime.isRunningUITest {
            translation = "MacTool UI 测试译文"
            document.state = .translated
            return
        }
        guard let provider else { return }
        let language = language
        let text = document.original
        document.state = .translating
        document.provider = provider.rawValue
        error = nil
        translation = ""
        translateTask = Task {
            do {
                let result = try await ScreenshotServices.translate(text, into: language, provider: provider)
                try Task.checkCancellation()
                translation = result
                document.state = .translated
            } catch is CancellationError {
                document.state = .idle
            } catch let failure {
                error = failure.localizedDescription
                document.state = .failed
            }
        }
    }

    private func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }
}

@available(macOS 15, *)
private struct AppleScreenshotTranslator: View {
    let text: String
    let language: String
    @Binding var translation: String
    @Binding var error: String?
    @State private var configuration: TranslationSession.Configuration?

    var body: some View {
        Button("开始翻译") {
            translation = ""
            error = nil
            let target = Locale.Language(identifier: language)
            if configuration?.target == target {
                configuration?.invalidate()
            } else {
                configuration = TranslationSession.Configuration(source: nil, target: target)
            }
        }
        .translationTask(configuration) { session in
            do {
                let box = SessionBox(session: session)
                let translatedText = try await Task { @MainActor in
                    try await box.session.translate(text).targetText
                }.value
                translation = translatedText
            } catch is CancellationError {
            } catch let failure {
                error = failure.localizedDescription
            }
        }
    }
}

struct FinderUploadPanel: View {
    let files: [URL]
    @State private var provider = ScreenshotUpload.ready.first
    @State private var running: Task<Void, Never>?
    @State private var output: [String] = []
    @State private var error: String?
    @State private var status = FinderUploadStatus()

    var body: some View {
        VStack(alignment: .leading) {
            if ScreenshotUpload.ready.isEmpty {
                Text("请先在截图设置中配置上传服务。")
                Button("打开截图设置…") {
                    if HostSettingsBridge.isTestHarness {
                        UnifiedSettings.shared.showPane(.screenshotGeneral)
                    } else {
                        HostSettingsBridge.openPluginSettings(pluginID: "com.mactool.feature.screenshot")
                    }
                }
            } else {
                Picker("上传服务", selection: $provider) {
                    ForEach(ScreenshotUpload.ready) { Text($0.label).tag(Optional($0)) }
                }
                Text("将向所选服务发送 \(files.count) 个文件。").foregroundStyle(.secondary)
                List(Array(files.enumerated()), id: \.offset) { _, url in
                    Text(url.lastPathComponent)
                }
                .frame(minHeight: 125)
                if !output.isEmpty { Text(output.joined(separator: "\n")).textSelection(.enabled) }
                if let error { Text(error).foregroundStyle(.red) }
                if let progress = status.progress {
                    ProgressView(value: progress)
                        .progressViewStyle(.linear)
                        .accessibilityLabel("上传进度")
                        .accessibilityValue(Text(progress.formatted(.percent.precision(.fractionLength(0)))))
                        .accessibilityIdentifier("finder-upload-progress")
                }
                HStack {
                    Button("开始上传") { upload() }.disabled(running != nil || provider == nil)
                    if running != nil { Button("取消") { running?.cancel() } }
                    if !output.isEmpty {
                        Button("复制链接") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(output.joined(separator: "\n"), forType: .string)
                        }
                    }
                }
            }
        }
        .padding(15).frame(width: 440)
        .onDisappear { running?.cancel() }
    }

    private func upload() {
        guard let provider else { return }
        output = []
        error = nil
        let status = status
        running = Task {
            defer { running = nil; status.progress = nil }
            for url in files {
                let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentTypeKey])
                let bytes = values?.fileSize ?? 0
                do {
                    try Task.checkCancellation()
                    guard bytes > 0, bytes <= 100 * 1024 * 1024 else { throw CaptureError.configuration }
                    let data = try Data(contentsOf: url, options: .mappedIfSafe)
                    status.progress = 0
                    let uploaded = try await provider.upload(
                        data: data, name: url.lastPathComponent,
                        type: values?.contentType?.preferredMIMEType ?? "application/octet-stream"
                    ) { value in
                        Task { @MainActor in status.progress = value }
                    }
                    UploadHistory.shared.append(UploadRecord(url: uploaded.absoluteString, fileName: url.lastPathComponent,
                                                             provider: provider.rawValue, byteCount: data.count))
                    output.append(uploaded.absoluteString)
                    status.progress = nil
                } catch is CancellationError {
                    return
                } catch let failure {
                    error = "\(url.lastPathComponent) · \(failure.localizedDescription)"
                    status.progress = nil
                }
            }
        }
    }
}

@MainActor
@Observable
private final class FinderUploadStatus {
    var progress: Double?
}

#endif
