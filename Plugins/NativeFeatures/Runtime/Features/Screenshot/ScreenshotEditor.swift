#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
import AppKit
import Observation
import SwiftUI
import Vision

@MainActor
@Observable
final class ScreenshotSession: NSObject, NSWindowDelegate {
    let edits: CaptureEdits
    let source: ScreenSelection?
    let history: UploadHistory
    private let previousApplication: NSRunningApplication?
    weak var controller: ScreenshotController?

    var result: String?
    var issue: String?
    var status: String?
    var active = false
    var showResult = false
    var showUploadHistory = false
    var uploadProgress: Double?
    var frameCount = 0
    var exportFormat = CaptureFiles.Format.png
    private var work: Task<Void, Never>?
    private var builder: ScrollImageBuilder?
    private weak var editorWindow: NSWindow?
    private var scrollPanel: NSPanel?

    init(image: CGImage, source: ScreenSelection?, previousApplication: NSRunningApplication?,
         controller: ScreenshotController, history: UploadHistory = .shared) {
        edits = CaptureEdits(image)
        self.source = source
        self.history = history
        self.previousApplication = previousApplication
        self.controller = controller
    }

    func windowWillClose(_ notification: Notification) {
        stop()
        controller?.releaseEditor(for: self)
    }

    func stop() {
        work?.cancel()
        work = nil
        active = false
        builder = nil
        scrollPanel?.orderOut(nil)
        scrollPanel = nil
    }

    // MARK: - UI smoke seams (only reachable under --ui-test-mode)

    /// Opens the real result sheet with a deterministic string so the three
    /// OCR actions can be driven offline instead of depending on Vision input.
    func presentUITestResult(_ text: String) {
        guard AppRuntime.isRunningUITest else { return }
        result = text
        showResult = true
    }

    /// Drives the same progress/history/result path as a real upload, with a
    /// local callback instead of a network provider.
    func startUITestUpload() {
        guard AppRuntime.isRunningUITest else { return }
        run {
            self.uploadProgress = 0
            defer { self.uploadProgress = nil }
            for value in [0.2, 0.5, 0.8, 1.0] {
                try Task.checkCancellation()
                try await Task.sleep(for: .milliseconds(value == 0.5 ? 900 : 180))
                self.uploadProgress = value
            }
            let record = UploadRecord(url: "https://example.invalid/mactool-ui-test.png",
                                      fileName: "mactool-ui-test.png", provider: "uitest", byteCount: 1024)
            self.history.append(record)
            self.result = record.url
            self.showResult = true
        }
    }

    func presentUITestUploadHistory() {
        guard AppRuntime.isRunningUITest else { return }
        showUploadHistory = true
    }

    func finishCopy() {
        do {
            guard let output = edits.render() else { throw CaptureError.encoding }
            try CaptureFiles.copy(output)
            if UserDefaults.standard.bool(forKey: "screenshot.savePNGToDesktop") {
                let desktop = URL.desktopDirectory.appending(path: CaptureFiles.suggestedName())
                try CaptureFiles.data(output).write(to: desktop, options: .atomic)
            }
            controller?.closeEditor(for: self)
        } catch {
            issue = error.localizedDescription
        }
    }

    func save() {
        guard let image = edits.render() else { issue = CaptureError.encoding.localizedDescription; return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [exportFormat.type]
        panel.nameFieldStringValue = CaptureFiles.suggestedName(exportFormat)
        let format = exportFormat
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try CaptureFiles.data(image, format: format).write(to: url, options: .atomic)
                self?.status = "已保存 \(url.lastPathComponent)"
            } catch {
                self?.issue = error.localizedDescription
            }
        }
    }

    func pin() {
        guard let image = edits.render() else { return }
        controller?.pin(image)
    }

    func recognize() {
        run {
            guard let image = self.edits.render(beautified: false) else { throw CaptureError.encoding }
            let text = try await ScreenshotServices.recognize(image)
            self.result = text
            self.showResult = true
        }
    }

    func scanCode() {
        run {
            guard let image = self.edits.render(beautified: false) else { throw CaptureError.encoding }
            let code = try await ScreenshotServices.detectCodes(image)
            self.result = code
            self.showResult = true
        }
    }

    func upload(_ provider: ScreenshotUpload) {
        run {
            guard let image = self.edits.render() else { throw CaptureError.encoding }
            let name = CaptureFiles.suggestedName()
            let data = try CaptureFiles.data(image)
            self.uploadProgress = 0
            defer { self.uploadProgress = nil }
            let url = try await provider.upload(data: data, name: name, type: "image/png") { value in
                Task { @MainActor in self.uploadProgress = value }
            }
            self.history.append(UploadRecord(url: url.absoluteString, fileName: name,
                                             provider: provider.rawValue, byteCount: data.count))
            self.result = url.absoluteString
            self.showResult = true
        }
    }

    func beginScrolling() async throws {
        guard let source, source.screenLocation != nil else { throw CaptureError.missingSource }
        let builder = ScrollImageBuilder()
        self.builder = builder
        switch await builder.append(edits.image) {
        case let .appended(count): frameCount = count
        default:
            builderReset()
            throw CaptureError.encoding
        }
    }

    func manualScroll() {
        editorWindow = NSApp.keyWindow
        run {
            try await self.beginScrolling()
            self.showScrollPanel()
        }
    }

    func takeNextFrame() {
        run { try await self.appendScrollingFrame(expectedFraction: nil) }
    }

    func finishScrolling() {
        run {
            guard let output = await self.builder?.render() else { throw CaptureError.encoding }
            self.edits.reset(output)
            self.restoreEditor()
        }
    }

    func autoScroll() {
        guard let source, let location = source.screenLocation else { return }
        editorWindow = NSApp.keyWindow
        run {
            try await self.beginScrolling()
            self.showScrollPanel(automatic: true)
            defer { if self.scrollPanel != nil { self.restoreEditor() } }
            try await Task.sleep(for: .milliseconds(180))

            var withoutProgress = 0
            for _ in 0..<65 {
                try Task.checkCancellation()
                if let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                       wheel1: -source.suggestedScrollDistance, wheel2: 0, wheel3: 0) {
                    event.location = location
                    SyntheticEventPoster.postSynthetic(event)
                }
                try await Task.sleep(for: .milliseconds(320))
                let preceding = self.frameCount
                if try await self.appendScrollingFrame(expectedFraction: 0.72) == false { break }
                if self.frameCount > preceding { withoutProgress = 0 } else { withoutProgress += 1 }
                if withoutProgress >= 2 { break }
            }
            if let output = await self.builder?.render() { self.edits.reset(output) }
            self.builderReset()
        }
    }

    @discardableResult
    private func appendScrollingFrame(expectedFraction: Double?) async throws -> Bool {
        guard let source, let builder else { throw CaptureError.missingSource }
        let image = try await ScreenImageSource.capture(source)
        let outcome = await builder.append(image, expectedFraction: expectedFraction)
        switch outcome {
        case let .appended(count):
            frameCount = count
            status = "已拼接 \(count) 帧"
        case .unchanged: status = "没有检测到新的页面内容"
        case .noOverlap: status = "当前画面与前一帧未能对齐，请缩短滚动距离"
        case .limit:
            status = "已达到长截图像素上限"
            return false
        }
        return true
    }

    private func showScrollPanel(automatic: Bool = false) {
        editorWindow?.orderOut(nil)
        if let previousApplication, previousApplication.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            previousApplication.activate()
        }
        let window = NSPanel(contentRect: .zero, styleMask: [.titled, .utilityWindow, .nonactivatingPanel],
                             backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.hidesOnDeactivate = false
        window.title = "MacTool · 长截图"
        window.contentViewController = NSHostingController(rootView: ScrollCaptureToolbar(session: self, automatic: automatic))
        if let display = NSScreen.main?.visibleFrame {
            window.setFrameTopLeftPoint(CGPoint(x: display.maxX - 350, y: display.maxY - 30))
        }
        scrollPanel = window
        window.orderFrontRegardless()
    }

    func cancelScroll() {
        work?.cancel()
        restoreEditor()
    }

    private func restoreEditor() {
        scrollPanel?.orderOut(nil)
        scrollPanel = nil
        builderReset()
        editorWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func builderReset() {
        builder = nil
        frameCount = 0
    }

    private func run(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !active else { return }
        active = true
        work = Task { [weak self] in
            defer {
                self?.active = false
                self?.work = nil
            }
            do {
                try await operation()
            } catch is CancellationError {
            } catch {
                self?.issue = error.localizedDescription
            }
        }
    }
}

struct ScreenshotEditor: View {
    let session: ScreenshotSession

    var body: some View {
        @Bindable var session = session
        @Bindable var edits = session.edits
        VStack(spacing: 0) {
            HStack(spacing: 5) {
                ForEach(MarkTool.allCases) { tool in
                    Button {
                        edits.tool = tool
                    } label: {
                        Image(systemName: tool.icon)
                    }
                    .buttonStyle(.bordered)
                    .tint(edits.tool == tool ? .accentColor : nil)
                    .help(tool.title)
                    .accessibilityLabel(tool.title)
                }
                ColorPicker("标注颜色", selection: $edits.color).labelsHidden()
                Slider(value: $edits.thickness, in: 1...14) { Text("线宽") }
                    .labelsHidden().frame(width: 65).help("线宽")
                Spacer(minLength: 3)
                Button { edits.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                    .disabled(!edits.canUndo).help("撤销").keyboardShortcut("z")
                Button { edits.redo() } label: { Image(systemName: "arrow.uturn.forward") }
                    .disabled(!edits.canRedo).help("重做").keyboardShortcut("z", modifiers: [.command, .shift])
            }
            .padding(8)
            if edits.tool == .text {
                TextField("在此输入文字，再点击图片定位", text: $edits.label)
                    .textFieldStyle(.roundedBorder).padding([.horizontal, .bottom], 8)
            }
            if edits.tool == .mosaic || edits.tool == .blur {
                HStack(spacing: 8) {
                    Text("强度").font(.caption).foregroundStyle(.secondary)
                    Picker("强度", selection: $edits.privacy) {
                        ForEach(Privacy.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented).labelsHidden().frame(width: 150)
                    Spacer()
                }
                .padding([.horizontal, .bottom], 8)
            }
            if edits.beautify {
                HStack(spacing: 15) {
                    ColorPicker("背景颜色", selection: $edits.background)
                    Slider(value: $edits.padding, in: 8...96) { Text("留白") }.frame(maxWidth: 220)
                }
                .padding(8)
            }
            GeometryReader { space in
                let maxWidth = max(1, space.size.width - 20)
                let maxHeight = max(1, space.size.height - 20)
                let ratio = min(maxWidth / CGFloat(edits.image.width), maxHeight / CGFloat(edits.image.height))
                let size = CGSize(width: CGFloat(edits.image.width) * ratio, height: CGFloat(edits.image.height) * ratio)
                let marks = edits.marks + [edits.draft].compactMap { $0 }
                ScreenshotCanvas(image: edits.image, redactions: edits.redactions, marks: marks)
                    .frame(width: size.width, height: size.height)
                    .contentShape(Rectangle())
                    .gesture(drawGesture(in: size))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("截图画布")
                    .accessibilityAddTraits(.isImage)
                    .accessibilityIdentifier("screenshot-editor-canvas")
            }
            .background(.black.opacity(0.14))

            HStack(spacing: 10) {
                Menu("工具") {
                    Button("旋转 90°") { edits.rotate() }
                    Button(edits.beautify ? "关闭美化" : "美化背景") { edits.beautify.toggle() }
                    Button("识别文字与翻译…") { session.recognize() }
                    Button("识别二维码…") { session.scanCode() }
                    Button("手动长截图…") { session.manualScroll() }.disabled(session.source?.screenLocation == nil)
                    Button("自动滚动截图") { session.autoScroll() }.disabled(session.source?.screenLocation == nil)
                }
                .disabled(session.active)
                Menu("上传") {
                    if ScreenshotUpload.ready.isEmpty {
                        Text("请先在设置中配置上传服务")
                    }
                    ForEach(ScreenshotUpload.ready) { provider in
                        Button(provider.label) { session.upload(provider) }
                            .disabled(session.active)
                    }
                    Divider()
                    Button("上传历史…") { session.showUploadHistory = true }
                }
                if let uploadProgress = session.uploadProgress {
                    ProgressView(value: uploadProgress)
                        .progressViewStyle(.linear)
                        .frame(width: 90)
                        .accessibilityLabel("上传进度")
                        .accessibilityValue(Text(uploadProgress.formatted(.percent.precision(.fractionLength(0)))))
                        .accessibilityIdentifier("screenshot-upload-progress")
                    Text(uploadProgress.formatted(.percent.precision(.fractionLength(0))))
                        .font(.caption2).monospacedDigit().foregroundStyle(.secondary)
                } else if session.active {
                    ProgressView().controlSize(.small)
                }
                if let status = session.status { Text(status).lineLimit(1).font(.caption).foregroundStyle(.secondary) }
                Spacer()
                if AppRuntime.isRunningUITest {
                    Button("测试上传") { session.startUITestUpload() }
                        .accessibilityIdentifier("screenshot-uitest-upload")
                    Button("测试上传历史") { session.presentUITestUploadHistory() }
                        .accessibilityIdentifier("screenshot-uitest-history")
                }
                Button("钉图") { session.pin() }
                Menu("存储") {
                    Button("保存 PNG…") { session.exportFormat = .png; session.save() }
                    Button("保存 JPEG…") { session.exportFormat = .jpeg; session.save() }
                }
                Button("复制并完成") { session.finishCopy() }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("screenshot-editor-copy")
            }
            .padding(9)
        }
        .sheet(isPresented: $session.showResult) {
            ScreenshotResultView(text: session.result ?? "")
        }
        .sheet(isPresented: $session.showUploadHistory) {
            UploadHistoryView(history: session.history)
        }
        .alert("截图", isPresented: Binding(
            get: { session.issue != nil }, set: { if !$0 { session.issue = nil } }
        )) {
            Button("确定") { session.issue = nil }
        } message: {
            Text(session.issue ?? "")
        }
    }

    private func drawGesture(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 0).onChanged { value in
            if session.edits.draft == nil { session.edits.begin(at: normalize(value.startLocation, size: size)) }
            session.edits.extend(to: normalize(value.location, size: size))
        }.onEnded { _ in
            session.edits.finish()
        }
    }

    private func normalize(_ point: CGPoint, size: CGSize) -> CGPoint {
        CGPoint(x: min(1, max(0, point.x / size.width)), y: min(1, max(0, point.y / size.height)))
    }
}

private struct ScrollCaptureToolbar: View {
    let session: ScreenshotSession
    let automatic: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(session.status ?? (automatic ? "正在滚动并拼接画面…" : "先在目标应用滚动，再添加当前画面"))
                .font(.caption)
            HStack {
                if !automatic {
                    Button("添加当前画面") { session.takeNextFrame() }.disabled(session.active)
                    Button("完成拼接") { session.finishScrolling() }.disabled(session.active)
                }
                Button("取消", role: .cancel) { session.cancelScroll() }
            }
        }
        .padding(10)
        .frame(width: 320, alignment: .leading)
    }
}

#endif
