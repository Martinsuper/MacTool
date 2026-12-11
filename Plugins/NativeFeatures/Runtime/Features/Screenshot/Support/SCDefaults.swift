#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
// Classic screenshot module restored from v1.0.6. Structural split done:
// L10n 文案与 SCDefaults 设置成员按主题拆至同目录扩展文件。
//  Adapted from capcap (https://github.com/realskyrin/capcap) — MIT License
//  Copyright (c) 2026 realskyrin
import Foundation

extension SCDefaults {
    /// An explicit selection applies to every image-to-text entry point.
    static var ocrProviderKind: OCRProviderKind {
        get {
            OCRProviderKind(rawValue: UserDefaults.standard.string(forKey: "ocr.provider") ?? "") ?? .apple
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "ocr.provider") }
    }
}

/// A language the app's UI can be displayed in. Raw values double as the
/// `appLanguage` UserDefaults value (kept stable for backward compatibility).
enum AppLanguage: String, CaseIterable {
    case zh
    case zhTW = "zh-Hant"
    case en
    case ja
    case ko
    case fr
    case ru
    case vi

    /// Folder name (without extension) of the matching `.lproj` bundle inside
    /// `capcap.app/Contents/Resources/`.
    var lprojName: String {
        switch self {
        case .zh: return "zh-Hans"
        case .zhTW: return "zh-Hant"
        default: return rawValue
        }
    }

    /// Native language name shown in the in-app language picker.
    var displayName: String {
        switch self {
        case .zh: return "简体中文"
        case .zhTW: return "繁體中文"
        case .en: return "English"
        case .ja: return "日本語"
        case .ko: return "한국어"
        case .fr: return "Français"
        case .ru: return "Русский"
        case .vi: return "Tiếng Việt"
        }
    }

    /// Best-effort match of the system's preferred languages to a supported
    /// app language — used on first launch before the user picks explicitly.
    static var systemDefault: AppLanguage {
        for code in Locale.preferredLanguages {
            let lower = code.lowercased()
            if lower.hasPrefix("zh-hant") ||
                lower.hasPrefix("zh-tw") ||
                lower.hasPrefix("zh-hk") ||
                lower.hasPrefix("zh-mo") {
                return .zhTW
            }
            if lower.hasPrefix("zh") { return .zh }
            if lower.hasPrefix("ja") { return .ja }
            if lower.hasPrefix("ko") { return .ko }
            if lower.hasPrefix("fr") { return .fr }
            if lower.hasPrefix("ru") { return .ru }
            if lower.hasPrefix("vi") { return .vi }
            if lower.hasPrefix("en") { return .en }
        }
        return .en
    }
}

extension Notification.Name {
    static let languageDidChange = Notification.Name("capcap.languageDidChange")
    static let historyCacheEnabledDidChange = Notification.Name("capcap.historyCacheEnabledDidChange")
    static let clipboardTextCacheEnabledDidChange = Notification.Name("capcap.clipboardTextCacheEnabledDidChange")
    static let historyCacheLimitDidChange = Notification.Name("capcap.historyCacheLimitDidChange")
    static let clipboardTextHistoryLimitDidChange = Notification.Name("capcap.clipboardTextHistoryLimitDidChange")
    static let historyDidUpdate = Notification.Name("capcap.historyDidUpdate")
    static let recordingSaveDirectoryDidChange = Notification.Name("capcap.recordingSaveDirectoryDidChange")
    static let historyPanelDisplayModesDidChange = Notification.Name("capcap.historyPanelDisplayModesDidChange")
    static let hotkeyDidChange = Notification.Name("capcap.hotkeyDidChange")
    static let editorShortcutsDidChange = Notification.Name("capcap.editorShortcutsDidChange")
    static let translationConfigDidChange = Notification.Name("capcap.translationConfigDidChange")
}

/// Centralized accessor for every user-facing string. Each property resolves a
/// key from the current language's `Localizable.strings`; the translations
/// themselves live in `Resources/<lang>.lproj/Localizable.strings`.
enum L10n {
    static var lang: AppLanguage { SCDefaults.language }

    static func s(_ key: String) -> String { Localizer.string(key) }

    // Settings
    static var settingsTitle: String { s("settingsTitle") }
    static var showMenuBarIcon: String { s("showMenuBarIcon") }
    static var permissionsHeader: String { s("permissionsHeader") }
    static var accessibilityPermission: String { s("accessibilityPermission") }
    static var accessibilityDescription: String { s("accessibilityDescription") }
    static var screenRecordingPermission: String { s("screenRecordingPermission") }
    static var screenRecordingDescription: String { s("screenRecordingDescription") }
    static var launchApp: String { s("launchApp") }
    static var launchAtLogin: String { s("launchAtLogin") }
    static var pinAcrossSpaces: String { s("pinAcrossSpaces") }
    static var pinAcrossSpacesHint: String { s("pinAcrossSpacesHint") }
    static var showCopyToast: String { s("showCopyToast") }
    static var showCopyToastHint: String { s("showCopyToastHint") }
    static var historyCacheToggleLabel: String { s("historyCacheToggleLabel") }
    static var historyCacheToggleHint: String { s("historyCacheToggleHint") }
    static var clipboardTextCacheToggleLabel: String { s("clipboardTextCacheToggleLabel") }
    static var clipboardTextCacheToggleHint: String { s("clipboardTextCacheToggleHint") }
    static var clipboardTextHistoryLimitLabel: String { s("clipboardTextHistoryLimitLabel") }
    static var historyCacheLabel: String { s("historyCacheLabel") }
    static var historyPanelDisplayModeLabel: String { s("historyPanelDisplayModeLabel") }
    static var historyPanelDisplayModeHint: String { s("historyPanelDisplayModeHint") }
    static var historyPanelDialogMode: String { s("historyPanelDialogMode") }
    static var historyPanelDialogModeHint: String { s("historyPanelDialogModeHint") }
    static var historyPanelNotchMode: String { s("historyPanelNotchMode") }
    static var historyPanelNotchModeHint: String { s("historyPanelNotchModeHint") }
    static var historyNotchTriggerLabel: String { s("historyNotchTriggerLabel") }
    static var historyNotchTriggerHover: String { s("historyNotchTriggerHover") }
    static var historyNotchTriggerClick: String { s("historyNotchTriggerClick") }
    static var countdownLabel: String { s("countdownLabel") }
    static var countdownHint: String { s("countdownHint") }
    static var countdownSecondsSuffix: String { s("countdownSecondsSuffix") }
    static var windowShadowToggleLabel: String { s("windowShadowToggleLabel") }
    static var windowShadowToggleHint: String { s("windowShadowToggleHint") }
    static var shadowSizeLabel: String { s("shadowSizeLabel") }
    static var windowShadowSizeHint: String { s("windowShadowSizeHint") }
    static var savePathTitle: String { s("savePathTitle") }
    static var savePathSubtitle: String { s("savePathSubtitle") }
    static var askSaveLocationLabel: String { s("askSaveLocationLabel") }
    static var askSaveLocationHint: String { s("askSaveLocationHint") }
    static var autoRevealSavedFilesLabel: String { s("autoRevealSavedFilesLabel") }
    static var autoRevealSavedFilesHint: String { s("autoRevealSavedFilesHint") }
    static var recordingSavePathLabel: String { s("recordingSavePathLabel") }
    static var recordingSaveFormatSettingLabel: String { s("recordingSaveFormatSettingLabel") }
    static var screenshotSavePathLabel: String { s("screenshotSavePathLabel") }
    static var savePathChoose: String { s("savePathChoose") }
    static var savePathReveal: String { s("savePathReveal") }
    static var chooseRecordingSavePathTitle: String { s("chooseRecordingSavePathTitle") }
    static var chooseScreenshotSavePathTitle: String { s("chooseScreenshotSavePathTitle") }
    static var screenshotQualityTitle: String { s("screenshotQualityTitle") }
    static var screenshotQualitySubtitle: String { s("screenshotQualitySubtitle") }
    static var screenshotQualityUploadLabel: String { s("screenshotQualityUploadLabel") }
    static var screenshotQualitySaveLabel: String { s("screenshotQualitySaveLabel") }
    static var screenshotQualityClipboardLabel: String { s("screenshotQualityClipboardLabel") }
    static var screenshotQualityOriginal: String { s("screenshotQualityOriginal") }
    static var screenshotQualityOriginalHint: String { s("screenshotQualityOriginalHint") }
    static var screenshotQualityCompressed: String { s("screenshotQualityCompressed") }
    static var screenshotQualityCompressedHint: String { s("screenshotQualityCompressedHint") }
    static var screenshotQualityCompressingUpload: String { s("screenshotQualityCompressingUpload") }
    static var screenshotQualityCompressingSave: String { s("screenshotQualityCompressingSave") }
    static var screenshotQualityCompressingClipboard: String { s("screenshotQualityCompressingClipboard") }
    static var screenshotCompressionFailed: String { s("screenshotCompressionFailed") }

    // Screenshot shortcut
    static var shortcutHeader: String { s("shortcutHeader") }
    static var shortcutHint: String { s("shortcutHint") }
    static var shortcutDefaultDisplay: String { s("shortcutDefaultDisplay") }
    static var shortcutSet: String { s("shortcutSet") }
    static var shortcutCancel: String { s("shortcutCancel") }
    static var shortcutWaiting: String { s("shortcutWaiting") }
    static var shortcutNeedsModifierTitle: String { s("shortcutNeedsModifierTitle") }
    static var shortcutNeedsModifier: String { s("shortcutNeedsModifier") }
    static var shortcutRestore: String { s("shortcutRestore") }

    // Pin-image shortcut
    static var quickPinShortcutHeader: String { s("quickPinShortcutHeader") }
    static var quickPinShortcutDefaultDisplay: String { s("quickPinShortcutDefaultDisplay") }
    static var quickPinShortcutClear: String { s("quickPinShortcutClear") }
    static var selectedImagePinShortcutHeader: String { s("selectedImagePinShortcutHeader") }
    static var selectedImagePinShortcutDefaultDisplay: String { s("selectedImagePinShortcutDefaultDisplay") }
    static var selectedImagePinShortcutClear: String { s("selectedImagePinShortcutClear") }
    static var clipboardImagePinShortcutHeader: String { s("clipboardImagePinShortcutHeader") }
    static var clipboardImagePinShortcutDefaultDisplay: String { s("clipboardImagePinShortcutDefaultDisplay") }
    static var clipboardImagePinShortcutClear: String { s("clipboardImagePinShortcutClear") }
    static var clipboardTextPinShortcutHeader: String { s("clipboardTextPinShortcutHeader") }
    static var clipboardTextPinShortcutDefaultDisplay: String { s("clipboardTextPinShortcutDefaultDisplay") }
    static var clipboardTextPinShortcutClear: String { s("clipboardTextPinShortcutClear") }
    static var selectedImagePinNoImage: String { s("selectedImagePinNoImage") }
    static var clipboardImagePinNoImage: String { s("clipboardImagePinNoImage") }
    static var clipboardTextPinNoText: String { s("clipboardTextPinNoText") }
    static var pinFromFinderHint: String { s("pinFromFinderHint") }
    static var pinFromClipboardHint: String { s("pinFromClipboardHint") }
    static var pinFromClipboardTextHint: String { s("pinFromClipboardTextHint") }
    static var pinToolbarClose: String { s("pinToolbarClose") }
    static var pinToolbarCopy: String { s("pinToolbarCopy") }
    static var pinToolbarDrag: String { s("pinToolbarDrag") }
    static var pinToolbarEdit: String { s("pinToolbarEdit") }
    static var pinToolbarEditText: String { s("pinToolbarEditText") }

    // Image-edit shortcuts
    static var selectedImageEditShortcutHeader: String { s("selectedImageEditShortcutHeader") }
    static var selectedImageEditShortcutHint: String { s("selectedImageEditShortcutHint") }
    static var selectedImageEditShortcutDefaultDisplay: String { s("selectedImageEditShortcutDefaultDisplay") }
    static var clipboardImageEditShortcutHeader: String { s("clipboardImageEditShortcutHeader") }
    static var clipboardImageEditShortcutHint: String { s("clipboardImageEditShortcutHint") }
    static var clipboardImageEditShortcutDefaultDisplay: String { s("clipboardImageEditShortcutDefaultDisplay") }
    static var textRecognitionShortcutHeader: String { s("textRecognitionShortcutHeader") }
    static var textRecognitionShortcutDefaultDisplay: String { s("textRecognitionShortcutDefaultDisplay") }
    static var copyImageTextShortcutHeader: String { s("copyImageTextShortcutHeader") }
    static var copyImageTextShortcutDefaultDisplay: String { s("copyImageTextShortcutDefaultDisplay") }
    static var screenshotTranslationShortcutHeader: String { s("screenshotTranslationShortcutHeader") }
    static var screenshotTranslationShortcutDefault: String { s("screenshotTranslationShortcutDefaultDisplay") }
    static var recordShortcutHeader: String { s("recordShortcutHeader") }
    static var recordShortcutDefaultDisplay: String { s("recordShortcutDefaultDisplay") }
    static var imageMergeShortcutHeader: String { s("imageMergeShortcutHeader") }
    static var imageMergeShortcutDefaultDisplay: String { s("imageMergeShortcutDefaultDisplay") }
    static var fileUploadShortcutHeader: String { s("fileUploadShortcutHeader") }
    static var finderUploadShortcutDefaultDisplay: String { s("finderUploadShortcutDefaultDisplay") }
    static var fullScreenScreenshotShortcutHeader: String { s("fullScreenScreenshotShortcutHeader") }
    static var fullScreenScreenshotShortcutDefault: String { s("fullScreenScreenshotShortcutDefaultDisplay") }
    static var colorPickerShortcutHeader: String { s("colorPickerShortcutHeader") }
    static var colorPickerShortcutDefaultDisplay: String { s("colorPickerShortcutDefaultDisplay") }

    // Magnifier lens panel (overlay magnifier lens panel)
    static var magnifierLensPanelCoordinatesLabel: String { s("magnifierLensPanelCoordinatesLabel") }
    static var magnifierLensPanelColorValueLabel: String { s("magnifierLensPanelColorValueLabel") }
    static var magnifierLensPanelCoordinates: String { s("magnifierLensPanelCoordinates") }
    static var magnifierLensPanelHex: String { s("magnifierLensPanelHex") }
    static var magnifierLensPanelRgb: String { s("magnifierLensPanelRgb") }
    static var magnifierLensPanelCopyHint: String { s("magnifierLensPanelCopyHint") }
    static var magnifierLensPanelFormatHint: String { s("magnifierLensPanelFormatHint") }
    static var magnifierLensPanelAspectFree: String { s("magnifierLensPanelAspectFree") }
    static var magnifierLensPanelAspectHint: String { s("magnifierLensPanelAspectHint") }
    static func magnifierLensPanelRgbString(r: Int, g: Int, b: Int) -> String {
        String(format: s("magnifierLensPanelRgbString"), r, g, b)
    }

    // Copy-to-clipboard shortcut (editor confirm)
    static var clipboardShortcutHeader: String { s("clipboardShortcutHeader") }
    static var clipboardShortcutHint: String { s("clipboardShortcutHint") }
    static var clipboardShortcutDefaultDisplay: String { s("clipboardShortcutDefaultDisplay") }

    // History navigation shortcuts (editor)
    static var previousHistoryImageShortcutHeader: String { s("previousHistoryImageShortcutHeader") }
    static var nextHistoryImageShortcutHeader: String { s("nextHistoryImageShortcutHeader") }
    static var historyPanelShortcutHeader: String { s("historyPanelShortcutHeader") }
    static var historyPanelShortcutDefaultDisplay: String { s("historyPanelShortcutDefaultDisplay") }

    // Save-to-file shortcut (editor save)
    static var fileSaveShortcutHeader: String { s("fileSaveShortcutHeader") }
    static var fileSaveShortcutHint: String { s("fileSaveShortcutHint") }

    // Shortcut conflict
    static var shortcutConflictTitle: String { s("shortcutConflictTitle") }
    static var shortcutConflictScreenshot: String { s("shortcutConflictScreenshot") }
    static var shortcutConflictCountdown: String { s("shortcutConflictCountdown") }
    static var shortcutConflictQuickPin: String { s("shortcutConflictQuickPin") }
    static var shortcutConflictSelectedImagePin: String { s("shortcutConflictSelectedImagePin") }
    static var shortcutConflictClipboardImagePin: String { s("shortcutConflictClipboardImagePin") }
    static var shortcutConflictClipboardTextPin: String { s("shortcutConflictClipboardTextPin") }
    static var shortcutConflictClipboard: String { s("shortcutConflictClipboard") }
    static var shortcutConflictFileSave: String { s("shortcutConflictFileSave") }
    static var shortcutConflictPreviousHistoryImage: String { s("shortcutConflictPreviousHistoryImage") }
    static var shortcutConflictNextHistoryImage: String { s("shortcutConflictNextHistoryImage") }
    static var shortcutConflictHistoryPanel: String { s("shortcutConflictHistoryPanel") }
    static var shortcutConflictSelectedImageEdit: String { s("shortcutConflictSelectedImageEdit") }
    static var shortcutConflictClipboardImageEdit: String { s("shortcutConflictClipboardImageEdit") }
    static var shortcutConflictTextRecognition: String { s("shortcutConflictTextRecognition") }
    static var shortcutConflictCopyImageText: String { s("shortcutConflictCopyImageText") }
    static var shortcutConflictScreenshotTranslation: String { s("shortcutConflictScreenshotTranslation") }
    static var shortcutConflictRecord: String { s("shortcutConflictRecord") }
    static var shortcutConflictImageMerge: String { s("shortcutConflictImageMerge") }
    static var shortcutConflictFileUpload: String { s("shortcutConflictFileUpload") }
    static var shortcutConflictFullScreenScreenshot: String { s("shortcutConflictFullScreenScreenshot") }
    static var shortcutConflictColorPicker: String { s("shortcutConflictColorPicker") }

    // Menu bar
    static var takeScreenshot: String { s("takeScreenshot") }
    static var takeFullScreenScreenshot: String { s("takeFullScreenScreenshot") }
    static var record: String { s("record") }
    static var mergeImages: String { s("mergeImages") }
    static var uploadFilesMenu: String { s("uploadFilesMenu") }
    static var colorPicker: String { s("colorPicker") }
    static var settings: String { s("settings") }
    static var quitApp: String { s("quitApp") }
    static var historyMenu: String { s("historyMenu") }
    static var historyClear: String { s("historyClear") }
    static var historyCleared: String { s("historyCleared") }
    static var historyShowInFinder: String { s("historyShowInFinder") }
    static var historyPanelLock: String { s("historyPanelLock") }
    static var historyPanelUnlock: String { s("historyPanelUnlock") }
    static var historyPanelMenu: String { s("historyPanelMenu") }
    static var historyPanelDeleteAll: String { s("historyPanelDeleteAll") }
    static func historyPanelDeleteSelected(_ count: Int) -> String {
        let key = count == 1 ? "historyPanelDeleteSelectedOne" : "historyPanelDeleteSelected"
        return String(format: s(key), count)
    }

    static func historyPanelDeletedSelected(_ count: Int) -> String {
        let key = count == 1 ? "historyPanelDeletedSelectedOne" : "historyPanelDeletedSelected"
        return String(format: s(key), count)
    }

    static var historyPanelFavorite: String { s("historyPanelFavorite") }
    static var historyPanelUnfavorite: String { s("historyPanelUnfavorite") }
    static var historyPanelItemFavorited: String { s("historyPanelItemFavorited") }
    static var historyPanelItemUnfavorited: String { s("historyPanelItemUnfavorited") }
    static var historyPanelFavoriteFailed: String { s("historyPanelFavoriteFailed") }
    static func historyDeletedSkippingFavorites(removed: Int, skipped: Int) -> String {
        String(format: s("historyDeletedSkippingFavorites"), removed, skipped)
    }

    static var historyPanelFilterAll: String { s("historyPanelFilterAll") }
    static var historyPanelFilterScreenshots: String { s("historyPanelFilterScreenshots") }
    static var historyPanelFilterGIF: String { s("historyPanelFilterGIF") }
    static var historyPanelFilterMP4: String { s("historyPanelFilterMP4") }
    static var historyPanelFilterColors: String { s("historyPanelFilterColors") }
    static var historyPanelFilterText: String { s("historyPanelFilterText") }
    static var historyPanelFilterFiles: String { s("historyPanelFilterFiles") }
    static var historyPanelFolder: String { s("historyPanelFolder") }
    static var historyPanelSearchFiles: String { s("historyPanelSearchFiles") }
    static var historyPanelSourceUnavailable: String { s("historyPanelSourceUnavailable") }
    static var historyPanelSourceUnavailableHint: String { s("historyPanelSourceUnavailableHint") }
    static var historyFilePreviewPrevious: String { s("historyFilePreviewPrevious") }
    static var historyFilePreviewNext: String { s("historyFilePreviewNext") }
    static var historyFilePreviewLoading: String { s("historyFilePreviewLoading") }
    static var historyFilePreviewRetry: String { s("historyFilePreviewRetry") }
    static var historyFilePreviewUnavailable: String { s("historyFilePreviewUnavailable") }
    static var historyPanelSearchColorsAndText: String { s("historyPanelSearchColorsAndText") }
    static var historyPanelSearchColors: String { s("historyPanelSearchColors") }
    static var historyPanelSearchText: String { s("historyPanelSearchText") }
    static var historyPanelClearSearch: String { s("historyPanelClearSearch") }
    static var historyPanelSearchNoResults: String { s("historyPanelSearchNoResults") }
    static var historyPreviewTextSaveFailed: String { s("historyPreviewTextSaveFailed") }
    static var historyPreviewCopyText: String { s("historyPreviewCopyText") }
    static var historyPreviewTranslateText: String { s("historyPreviewTranslateText") }
    static var historyPreviewConvertToQRCode: String { s("historyPreviewConvertToQRCode") }
    static var historyPreviewQRCodeTooLong: String { s("historyPreviewQRCodeTooLong") }
    static var historyPreviewOriginalText: String { s("historyPreviewOriginalText") }
    static var historyPreviewQRCodeTitle: String { s("historyPreviewQRCodeTitle") }
    static var historyPanelCopyHint: String { s("historyPanelCopyHint") }
    static var historyPanelCopyDragHint: String { s("historyPanelCopyDragHint") }
    static var historyPanelCopyMarkdownLink: String { s("historyPanelCopyMarkdownLink") }
    static var historyPanelCopyPlainLink: String { s("historyPanelCopyPlainLink") }
    static var historyPanelEmpty: String { s("historyPanelEmpty") }
    static var historyPanelShortcutGuide: String { s("historyPanelShortcutGuide") }
    static var historyPanelShortcutGuideHide: String { s("historyPanelShortcutGuideHide") }
    static var historyPanelShortcutKeyClick: String { s("historyPanelShortcutKeyClick") }
    static var historyPanelShortcutKeyDrag: String { s("historyPanelShortcutKeyDrag") }
    static var historyPanelShortcutKeySpace: String { s("historyPanelShortcutKeySpace") }
    static var historyPanelShortcutSearch: String { s("historyPanelShortcutSearch") }
    static var historyPanelShortcutSwitchFilter: String { s("historyPanelShortcutSwitchFilter") }
    static var historyPanelShortcutSwitchItem: String { s("historyPanelShortcutSwitchItem") }
    static var historyPanelShortcutToggleSelection: String { s("historyPanelShortcutToggleSelection") }
    static var historyPanelShortcutRangeSelection: String { s("historyPanelShortcutRangeSelection") }
    static var historyPanelShortcutSelectAll: String { s("historyPanelShortcutSelectAll") }
    static var historyPanelShortcutCancel: String { s("historyPanelShortcutCancel") }
    static var historyPanelShortcutCopyItem: String { s("historyPanelShortcutCopyItem") }
    static var historyPanelShortcutDragItem: String { s("historyPanelShortcutDragItem") }
    static var historyPanelShortcutOpenPreview: String { s("historyPanelShortcutOpenPreview") }
    static var historyPanelShortcutBrowsePreview: String { s("historyPanelShortcutBrowsePreview") }
    static var historyPanelShortcutClosePreview: String { s("historyPanelShortcutClosePreview") }
    static var historyPanelShortcutCopyPreview: String { s("historyPanelShortcutCopyPreview") }
    static var historyPanelShortcutEditImage: String { s("historyPanelShortcutEditImage") }
    static var historyPanelShortcutPinImage: String { s("historyPanelShortcutPinImage") }
    static var historyPanelShortcutUploadImage: String { s("historyPanelShortcutUploadImage") }
    static var historyPanelShortcutTranslateText: String { s("historyPanelShortcutTranslateText") }
    static var historyPanelShortcutQRCode: String { s("historyPanelShortcutQRCode") }
    static var historyPanelShortcutToggleGuide: String { s("historyPanelShortcutToggleGuide") }

    // Cursor chip
    static var dragToScreenshot: String { s("dragToScreenshot") }
    static var dragToQuickPin: String { s("dragToQuickPin") }
    static var dragToScreenshotAspectFree: String { s("dragToScreenshotAspectFree") }
    static func dragToScreenshotAspect(_ ratio: String) -> String {
        String(format: s("dragToScreenshotAspect"), ratio)
    }

    static var dragToTextRecognition: String { s("dragToTextRecognition") }
    static var dragToCopyImageText: String { s("dragToCopyImageText") }
    static var dragToScreenshotTranslation: String { s("dragToScreenshotTranslation") }
    static var dragToRecord: String { s("dragToRecord") }
    static var dragToRecordAspectFree: String { s("dragToRecordAspectFree") }
    static func dragToRecordAspect(_ ratio: String) -> String {
        String(format: s("dragToRecordAspect"), ratio)
    }

    // Toast
    static var copiedToClipboard: String { s("copiedToClipboard") }
    static var mergedLongScreenshot: String { s("mergedLongScreenshot") }
    static var autoScrollPermissionNeeded: String { s("autoScrollPermissionNeeded") }
    static var cropLongScreenshotHint: String { s("cropLongScreenshotHint") }
    static var scrollCaptureHint: String { s("scrollCaptureHint") }
    static var scrollCaptureManualHint: String { s("scrollCaptureManualHint") }
    static var finderEditExitHint: String { s("finderEditExitHint") }
    static var clipboardEditExitHint: String { s("clipboardEditExitHint") }
    static var pinEditExitHint: String { s("pinEditExitHint") }
    static var fullScreenEditExitHint: String { s("fullScreenEditExitHint") }
    static var editSuspendedToast: String { s("editSuspendedToast") }
    static var editSuspendedResumeToast: String { s("editSuspendedResumeToast") }
    static var fullScreenScreenshotFailed: String { s("fullScreenScreenshotFailed") }
    static var openImageNoImage: String { s("openImageNoImage") }
    static var selectedImageEditNoImage: String { s("selectedImageEditNoImage") }
    static var clipboardImageEditNoImage: String { s("clipboardImageEditNoImage") }
    static var mergeEditExitHint: String { s("mergeEditExitHint") }
    static var imageMergeNeedTwoImages: String { s("imageMergeNeedTwoImages") }
    static var imageMergeSomeImagesSkipped: String { s("imageMergeSomeImagesSkipped") }
    static var imageMergeNoClipboardImage: String { s("imageMergeNoClipboardImage") }
    static var imageMergeFailed: String { s("imageMergeFailed") }
    static var imageMergeSaved: String { s("imageMergeSaved") }
    static func recordingSaved(to path: String) -> String {
        String(format: s("recordingSaved"), path)
    }

    static var recordingCancelled: String { s("recordingCancelled") }
    static var recordingExportingGIF: String { s("recordingExportingGIF") }
    static var saveRecording: String { s("saveRecording") }
    static var saveRecordingPrompt: String { s("saveRecordingPrompt") }
    static var recordingFormatLabel: String { s("recordingFormatLabel") }
    static var recordingFormatManual: String { s("recordingFormatManual") }
    static var recordingFormatMP4: String { s("recordingFormatMP4") }
    static var recordingFormatGIF: String { s("recordingFormatGIF") }
    static var recordingFormatChoiceTitle: String { s("recordingFormatChoiceTitle") }
    static var recordingFormatChoiceMessage: String { s("recordingFormatChoiceMessage") }

    // Recording audio
    static var recordingSystemAudioLabel: String { s("recordingSystemAudioLabel") }
    static var recordingSystemAudioHint: String { s("recordingSystemAudioHint") }
    static var recordingMicrophoneLabel: String { s("recordingMicrophoneLabel") }
    static var recordingMicrophoneHint: String { s("recordingMicrophoneHint") }
    static var recordingMicrophoneDeniedTitle: String { s("recordingMicrophoneDeniedTitle") }
    static var recordingMicrophoneDeniedMessage: String { s("recordingMicrophoneDeniedMessage") }
    static var recordingMicrophoneOpenSettings: String { s("recordingMicrophoneOpenSettings") }
    static var recordingMicrophoneTooltipOn: String { s("recordingMicrophoneTooltipOn") }
    static var recordingMicrophoneTooltipOff: String { s("recordingMicrophoneTooltipOff") }
    static var recordingSystemAudioTooltipOn: String { s("recordingSystemAudioTooltipOn") }
    static var recordingSystemAudioTooltipOff: String { s("recordingSystemAudioTooltipOff") }
    static var recordingMicrophoneDeviceLabel: String { s("recordingMicrophoneDeviceLabel") }
    static var recordingMicrophoneDeviceDefault: String { s("recordingMicrophoneDeviceDefault") }
    static var recordingMicrophoneDeviceMenuHint: String { s("recordingMicrophoneDeviceMenuHint") }
    static var recordingSystemAudioChangeFailed: String { s("recordingSystemAudioChangeFailed") }
    static var recordingMicrophoneStartFailed: String { s("recordingMicrophoneStartFailed") }

    // Microphone permission row
    static var microphonePermission: String { s("microphonePermission") }
    static var microphoneDescription: String { s("microphoneDescription") }
    static func screenshotSaved(to path: String) -> String {
        String(format: s("screenshotSaved"), path)
    }

    static var recordingStop: String { s("recordingStop") }
    static var recordingPause: String { s("recordingPause") }
    static var recordingResume: String { s("recordingResume") }
    static func recordingFailed(_ message: String) -> String {
        String(format: s("recordingFailed"), message)
    }

    static func screenshotSaveFailed(_ message: String) -> String {
        String(format: s("screenshotSaveFailed"), message)
    }

    static func colorCopied(_ hex: String) -> String {
        String(format: s("colorCopied"), hex)
    }

    static var qrCodeCopied: String { s("qrCodeCopied") }
    static var qrCodeNotFound: String { s("qrCodeNotFound") }

    // Toolbar tooltips
    static var tipRectangle: String { s("tipRectangle") }
    static var tipEllipse: String { s("tipEllipse") }
    static var tipArrow: String { s("tipArrow") }
    static var tipLine: String { s("tipLine") }
    static var tipPen: String { s("tipPen") }
    static var tipMarker: String { s("tipMarker") }
    static var tipSpotlight: String { s("tipSpotlight") }
    static var tipMosaic: String { s("tipMosaic") }
    static var mosaicGranularity: String { s("mosaicGranularity") }
    static var mosaicBlur: String { s("mosaicBlur") }
    static var mosaicBlurAmount: String { s("mosaicBlurAmount") }
    static var tipEraser: String { s("tipEraser") }
    static var tipMagnifier: String { s("tipMagnifier") }
    static var tipNumbered: String { s("tipNumbered") }
    static var tipText: String { s("tipText") }
    static var tipQRCode: String { s("tipQRCode") }
    static var tipEmoji: String { s("tipEmoji") }
    static var tipMoreEmoji: String { s("tipMoreEmoji") }
    static var tipMoreBeautifyPresets: String { s("tipMoreBeautifyPresets") }
    static var tipInsertImage: String { s("tipInsertImage") }
    static var tipColorPicker: String { s("tipColorPicker") }
    static var tipPickedInkBottle: String { s("tipPickedInkBottle") }
    static var tipUndo: String { s("tipUndo") }
    static var tipRedo: String { s("tipRedo") }
    static var tipMoveSelection: String { s("tipMoveSelection") }
    static var tipScrollCapture: String { s("tipScrollCapture") }
    static var tipBeautify: String { s("tipBeautify") }
    static var tipRotate: String { s("tipRotate") }
    static var tipRotateLeft: String { s("tipRotateLeft") }
    static var tipRotateRight: String { s("tipRotateRight") }
    static var tipOCR: String { s("tipOCR") }
    static var tipScreenshotTranslate: String { s("tipScreenshotTranslate") }
    static var tipSave: String { s("tipSave") }
    static var tipPin: String { s("tipPin") }
    static var tipRecord: String { s("tipRecord") }
    static var windowCapturePreparing: String { s("windowCapturePreparing") }
    static var tipCancel: String { s("tipCancel") }
    static var tipConfirm: String { s("tipConfirm") }
    static var tipScrollCropConfirm: String { s("tipScrollCropConfirm") }
    static var copyQRCodeContent: String { s("copyQRCodeContent") }

    // Beautify
    static var beautify: String { s("beautify") }
    static var beautifyPresetTransparent: String { s("beautifyPresetTransparent") }
    static var beautifyPresetPeachBlue: String { s("beautifyPresetPeachBlue") }
    static var beautifyPresetMintTeal: String { s("beautifyPresetMintTeal") }
    static var beautifyPresetPeachPink: String { s("beautifyPresetPeachPink") }
    static var beautifyPresetBluePurple: String { s("beautifyPresetBluePurple") }
    static var beautifyPresetWarmOrange: String { s("beautifyPresetWarmOrange") }
    static var beautifyPresetTealPink: String { s("beautifyPresetTealPink") }
    static var beautifyPresetDeepPurple: String { s("beautifyPresetDeepPurple") }
    static var beautifyPresetNeutralGray: String { s("beautifyPresetNeutralGray") }
    static var beautifyPresetWallpaper: String { s("beautifyPresetWallpaper") }
    static var beautifyPresetAurora: String { s("beautifyPresetAurora") }
    static var beautifyPresetSunsetGlow: String { s("beautifyPresetSunsetGlow") }
    static var beautifyPresetOceanBlue: String { s("beautifyPresetOceanBlue") }
    static var beautifyPresetLavenderMist: String { s("beautifyPresetLavenderMist") }
    static var beautifyPresetForestMint: String { s("beautifyPresetForestMint") }
    static var beautifyPresetRoseGold: String { s("beautifyPresetRoseGold") }
    static var beautifyPresetMorningSky: String { s("beautifyPresetMorningSky") }
    static var beautifyPresetCandyPop: String { s("beautifyPresetCandyPop") }
}

struct SCDefaults {
    static var defaults: UserDefaults {
        UserDefaults.standard
    }

    static var doubleTapInterval: TimeInterval {
        get {
            let val = defaults.double(forKey: "doubleTapInterval")
            return val > 0 ? val : 0.3
        }
        set {
            defaults.set(newValue, forKey: "doubleTapInterval")
        }
    }

    // Custom screenshot hotkey. When the key is absent, no custom hotkey is set
    // (fall back to double-tap ⌘). keyCode 0 is a valid value — it is the `A` key
    // (kVK_ANSI_A) — so presence must be checked via `hasCustomScreenshotHotkey`,
    // never by comparing the key code to 0.
    // Modifiers are stored using Carbon flags (cmdKey | shiftKey | optionKey | controlKey).

    static var screenshotHotkeyKeyCode: Int {
        get { defaults.integer(forKey: "screenshotHotkeyKeyCode") }
        set { defaults.set(newValue, forKey: "screenshotHotkeyKeyCode") }
    }

    static var screenshotHotkeyModifiers: Int {
        get { defaults.integer(forKey: "screenshotHotkeyModifiers") }
        set { defaults.set(newValue, forKey: "screenshotHotkeyModifiers") }
    }

    static var hasCustomScreenshotHotkey: Bool {
        defaults.object(forKey: "screenshotHotkeyKeyCode") != nil
    }

    static func clearScreenshotHotkey() {
        defaults.removeObject(forKey: "screenshotHotkeyKeyCode")
        defaults.removeObject(forKey: "screenshotHotkeyModifiers")
    }

    static let selectionAspectRatioPresets: [CGFloat] = [
        1.0,
        2.35,
        3.0,
        3.0 / 2.0,
        4.0 / 3.0,
        9.0 / 16.0,
        16.0 / 9.0
    ]

    // 拆分迁回的存储常量（扩展不得含存储属性）
    static let defaultImageFilenameTemplate = "capcap-{date}-{time}-{rand:8}"
    static let defaultRecordingFilenameTemplate = "capcap-rec-{date}-{time}-{rand:8}"

    static let editorLineWidthMin: Double = 1
    static let editorLineWidthMax: Double = 16
    static let markerLineWidthMax: Double = 10
    static let numberSizeMin: Double = 1
    static let numberSizeDefault: Double = 5
    static let numberSizeMax: Double = 25

    static let mosaicBlockSizeMin: Double = 4
    static let mosaicBlockSizeMax: Double = 48

    static let mosaicBlurRadiusMin: Double = 1
    static let mosaicBlurRadiusMax: Double = 48

    static let textFontSizeMin: Double = 10
    static let textFontSizeMax: Double = 100

    static let historyCacheMin: Int = 10
    static let historyCacheMax: Int = 200
    static let historyCacheStep: Int = 10
    static let clipboardTextHistoryLimitMin: Int = 50
    static let clipboardTextHistoryLimitMax: Int = 500
    static let clipboardTextHistoryLimitStep: Int = 50

    static let countdownSecondsMin: Int = 3
    static let countdownSecondsMax: Int = 10

    static let windowShadowSizeMin: Double = 6
    static let windowShadowSizeMax: Double = 60
}

// MARK: - Minimal stand-ins for capcap features not ported to MacTool

// (recording export and image-merge templates are persisted by SCDefaults
// but only consumed by UI that was not ported.)

enum ScreenRecordingFormat: String {
    case mp4
    case gif
}

enum RecordingSavePreference: String {
    case manual
    case gif
    case mp4
}

enum ImageMergeTemplate: Int {
    case horizontal
    case vertical
    case grid
    case longStitch
}

#endif
