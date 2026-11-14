//  Adapted from capcap (https://github.com/realskyrin/capcap) — MIT License
//  Copyright (c) 2026 realskyrin
import AppKit

/// Coordinates the active upload: shows the floating progress chip, runs the
/// provider upload, copies the URL on success, surfaces a toast either way.
final class UploadManager {
    static let shared = UploadManager()

    private var inFlight = false
    private var progressWindow: UploadProgressWindow?

    private init() {}

    func upload(image: NSImage, on screen: NSScreen?) {
        guard !inFlight else { return }
        guard let kind = SCDefaults.defaultUploadProviderKind else {
            ScreenshotToast.show(message: L10n.uploadNoProvider, on: screen)
            return
        }
        guard let config = ProviderConfigStore.load(kind: kind) else {
            ScreenshotToast.show(message: L10n.uploadNoProvider, on: screen)
            return
        }
        let providerType = Uploaders.provider(for: kind)
        if let err = providerType.validate(config) {
            ScreenshotToast.show(message: err, on: screen)
            return
        }
        inFlight = true
        let quality = SCDefaults.screenshotUploadQuality
        if quality.usesLossyCompression {
            ScreenshotToast.show(message: L10n.screenshotQualityCompressingUpload, on: screen, duration: 600)
        }

        ImageOutputEncoder.encodeAsync(image: image, quality: quality) { [weak self] result in
            guard let self else { return }
            if quality.usesLossyCompression {
                ScreenshotToast.dismiss()
            }

            switch result {
            case .failure:
                self.inFlight = false
                () // capcap 截图历史库未移植
                ScreenshotToast.show(message: L10n.screenshotCompressionFailed, on: screen, duration: 3.0)
            case .success(let output):
                let fileName = FilenameTemplate.imageFileName(
                    for: image,
                    fileExtension: output.fileExtension,
                    imageSize: output.pixelSize
                )

                let window = UploadProgressWindow(provider: kind.displayName)
                window.show(on: screen)
                self.progressWindow = window

                providerType.upload(
                    data: output.data,
                    fileName: fileName,
                    contentType: output.contentType,
                    config: config,
                    progress: { [weak self] pct in
                        self?.progressWindow?.setProgress(pct)
                    },
                    completion: { [weak self] result in
                        guard let self else { return }
                        self.inFlight = false
                        self.progressWindow?.dismiss()
                        self.progressWindow = nil
                        switch result {
                        case .success(let url):
                            let asMarkdown = SCDefaults.copyUploadAsMarkdown
                            let copyText = asMarkdown
                                ? "![](\(url.absoluteString))"
                                : url.absoluteString
                            let pasteboard = NSPasteboard.general
                            pasteboard.clearContents()
                            pasteboard.setString(copyText, forType: .string)
                            () // capcap 截图历史库未移植
                            ScreenshotToast.show(
                                message: asMarkdown ? L10n.uploadCopiedMarkdown : L10n.uploadCopied,
                                on: screen
                            )
                        case .failure(let err):
                            () // capcap 截图历史库未移植
                            let msg = (err as? UploadError)?.errorDescription
                                ?? err.localizedDescription
                            ScreenshotToast.show(message: "\(L10n.uploadFailedPrefix) \(msg)", on: screen)
                        }
                    }
                )
            }
        }
    }

}
