#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
//  Adapted from capcap (https://github.com/realskyrin/capcap) — MIT License
//  Copyright (c) 2026 realskyrin
//  自 SCDefaults.swift 拆分（扩展文件）。
import Foundation

extension SCDefaults {
    static var selectionAspectRatio: Double {
        get {
            let ratio = defaults.double(forKey: "selectionAspectRatio")
            return ratio > 0 && ratio.isFinite ? ratio : 0
        }
        set {
            guard newValue > 0, newValue.isFinite else {
                clearSelectionAspectRatio()
                return
            }
            defaults.set(newValue, forKey: "selectionAspectRatio")
        }
    }

    static var hasSelectionAspectRatio: Bool {
        defaults.object(forKey: "selectionAspectRatio") != nil && selectionAspectRatio > 0
    }

    static func clearSelectionAspectRatio() {
        defaults.removeObject(forKey: "selectionAspectRatio")
    }

    static func clearLegacyPinHotkey() {
        defaults.removeObject(forKey: "pinHotkeyKeyCode")
        defaults.removeObject(forKey: "pinHotkeyModifiers")
    }

    // Custom pin-image hotkeys. They are global Carbon hotkeys with no
    // defaults: users opt in from Settings. Quick Pin captures a screen
    // selection; the other shortcuts read Finder or clipboard content.

    static var quickPinHotkeyKeyCode: Int {
        get { defaults.integer(forKey: "quickPinHotkeyKeyCode") }
        set { defaults.set(newValue, forKey: "quickPinHotkeyKeyCode") }
    }

    static var quickPinHotkeyModifiers: Int {
        get { defaults.integer(forKey: "quickPinHotkeyModifiers") }
        set { defaults.set(newValue, forKey: "quickPinHotkeyModifiers") }
    }

    static var hasCustomQuickPinHotkey: Bool {
        defaults.object(forKey: "quickPinHotkeyKeyCode") != nil
    }

    static func clearQuickPinHotkey() {
        defaults.removeObject(forKey: "quickPinHotkeyKeyCode")
        defaults.removeObject(forKey: "quickPinHotkeyModifiers")
    }

    static var selectedImagePinHotkeyKeyCode: Int {
        get { defaults.integer(forKey: "selectedImagePinHotkeyKeyCode") }
        set { defaults.set(newValue, forKey: "selectedImagePinHotkeyKeyCode") }
    }

    static var selectedImagePinHotkeyModifiers: Int {
        get { defaults.integer(forKey: "selectedImagePinHotkeyModifiers") }
        set { defaults.set(newValue, forKey: "selectedImagePinHotkeyModifiers") }
    }

    static var hasCustomSelectedImagePinHotkey: Bool {
        defaults.object(forKey: "selectedImagePinHotkeyKeyCode") != nil
    }

    static func clearSelectedImagePinHotkey() {
        defaults.removeObject(forKey: "selectedImagePinHotkeyKeyCode")
        defaults.removeObject(forKey: "selectedImagePinHotkeyModifiers")
    }

    static var clipboardImagePinHotkeyKeyCode: Int {
        get { defaults.integer(forKey: "clipboardImagePinHotkeyKeyCode") }
        set { defaults.set(newValue, forKey: "clipboardImagePinHotkeyKeyCode") }
    }

    static var clipboardImagePinHotkeyModifiers: Int {
        get { defaults.integer(forKey: "clipboardImagePinHotkeyModifiers") }
        set { defaults.set(newValue, forKey: "clipboardImagePinHotkeyModifiers") }
    }

    static var hasCustomClipboardImagePinHotkey: Bool {
        defaults.object(forKey: "clipboardImagePinHotkeyKeyCode") != nil
    }

    static func clearClipboardImagePinHotkey() {
        defaults.removeObject(forKey: "clipboardImagePinHotkeyKeyCode")
        defaults.removeObject(forKey: "clipboardImagePinHotkeyModifiers")
    }

    static var clipboardTextPinHotkeyKeyCode: Int {
        get { defaults.integer(forKey: "clipboardTextPinHotkeyKeyCode") }
        set { defaults.set(newValue, forKey: "clipboardTextPinHotkeyKeyCode") }
    }

    static var clipboardTextPinHotkeyModifiers: Int {
        get { defaults.integer(forKey: "clipboardTextPinHotkeyModifiers") }
        set { defaults.set(newValue, forKey: "clipboardTextPinHotkeyModifiers") }
    }

    static var hasCustomClipboardTextPinHotkey: Bool {
        defaults.object(forKey: "clipboardTextPinHotkeyKeyCode") != nil
    }

    static func clearClipboardTextPinHotkey() {
        defaults.removeObject(forKey: "clipboardTextPinHotkeyKeyCode")
        defaults.removeObject(forKey: "clipboardTextPinHotkeyModifiers")
    }

    static func resetShortcutHotkeysToDefaults() {
        clearScreenshotHotkey()
        clearLegacyPinHotkey()
        clearQuickPinHotkey()
        clearSelectedImagePinHotkey()
        clearClipboardImagePinHotkey()
        clearClipboardTextPinHotkey()
        clearSelectedImageEditHotkey()
        clearClipboardImageEditHotkey()
        clearTextRecognitionHotkey()
        clearCopyImageTextHotkey()
        clearScreenshotTranslationHotkey()
        clearRecordHotkey()
        clearImageMergeHotkey()
        clearFinderUploadHotkey()
        clearFullScreenScreenshotHotkey()
        clearColorPickerHotkey()
        clearClipboardHotkey()
        clearFileSaveHotkey()
        clearPreviousHistoryImageHotkey()
        clearNextHistoryImageHotkey()
        clearHistoryPanelHotkey()
    }

    // Custom image-edit hotkeys. They are global Carbon hotkeys with no
    // defaults: users opt in from Settings. The selected-image shortcut reads
    // one image selected in Finder; the clipboard-image shortcut reads only
    // the clipboard image.

    static var selectedImageEditHotkeyKeyCode: Int {
        get { defaults.integer(forKey: "selectedImageEditHotkeyKeyCode") }
        set { defaults.set(newValue, forKey: "selectedImageEditHotkeyKeyCode") }
    }

    static var selectedImageEditHotkeyModifiers: Int {
        get { defaults.integer(forKey: "selectedImageEditHotkeyModifiers") }
        set { defaults.set(newValue, forKey: "selectedImageEditHotkeyModifiers") }
    }

    static var hasCustomSelectedImageEditHotkey: Bool {
        defaults.object(forKey: "selectedImageEditHotkeyKeyCode") != nil
    }

    static func clearSelectedImageEditHotkey() {
        defaults.removeObject(forKey: "selectedImageEditHotkeyKeyCode")
        defaults.removeObject(forKey: "selectedImageEditHotkeyModifiers")
    }

    static var clipboardImageEditHotkeyKeyCode: Int {
        get { defaults.integer(forKey: "clipboardImageEditHotkeyKeyCode") }
        set { defaults.set(newValue, forKey: "clipboardImageEditHotkeyKeyCode") }
    }

    static var clipboardImageEditHotkeyModifiers: Int {
        get { defaults.integer(forKey: "clipboardImageEditHotkeyModifiers") }
        set { defaults.set(newValue, forKey: "clipboardImageEditHotkeyModifiers") }
    }

    static var hasCustomClipboardImageEditHotkey: Bool {
        defaults.object(forKey: "clipboardImageEditHotkeyKeyCode") != nil
    }

    static func clearClipboardImageEditHotkey() {
        defaults.removeObject(forKey: "clipboardImageEditHotkeyKeyCode")
        defaults.removeObject(forKey: "clipboardImageEditHotkeyModifiers")
    }

    // Custom OCR/translation hotkeys. They are global Carbon hotkeys with no
    // defaults: users opt in from Settings, then select a region that is sent
    // straight to the corresponding result panel.

    static var textRecognitionHotkeyKeyCode: Int {
        get { defaults.integer(forKey: "textRecognitionHotkeyKeyCode") }
        set { defaults.set(newValue, forKey: "textRecognitionHotkeyKeyCode") }
    }

    static var textRecognitionHotkeyModifiers: Int {
        get { defaults.integer(forKey: "textRecognitionHotkeyModifiers") }
        set { defaults.set(newValue, forKey: "textRecognitionHotkeyModifiers") }
    }

    static var hasCustomTextRecognitionHotkey: Bool {
        defaults.object(forKey: "textRecognitionHotkeyKeyCode") != nil
    }

    static func clearTextRecognitionHotkey() {
        defaults.removeObject(forKey: "textRecognitionHotkeyKeyCode")
        defaults.removeObject(forKey: "textRecognitionHotkeyModifiers")
    }

    static var copyImageTextHotkeyKeyCode: Int {
        get { defaults.integer(forKey: "copyImageTextHotkeyKeyCode") }
        set { defaults.set(newValue, forKey: "copyImageTextHotkeyKeyCode") }
    }

    static var copyImageTextHotkeyModifiers: Int {
        get { defaults.integer(forKey: "copyImageTextHotkeyModifiers") }
        set { defaults.set(newValue, forKey: "copyImageTextHotkeyModifiers") }
    }

    static var hasCustomCopyImageTextHotkey: Bool {
        defaults.object(forKey: "copyImageTextHotkeyKeyCode") != nil
    }

    static func clearCopyImageTextHotkey() {
        defaults.removeObject(forKey: "copyImageTextHotkeyKeyCode")
        defaults.removeObject(forKey: "copyImageTextHotkeyModifiers")
    }

    static var screenshotTranslationHotkeyKeyCode: Int {
        get { defaults.integer(forKey: "screenshotTranslationHotkeyKeyCode") }
        set { defaults.set(newValue, forKey: "screenshotTranslationHotkeyKeyCode") }
    }

    static var screenshotTranslationHotkeyModifiers: Int {
        get { defaults.integer(forKey: "screenshotTranslationHotkeyModifiers") }
        set { defaults.set(newValue, forKey: "screenshotTranslationHotkeyModifiers") }
    }

    static var hasCustomScreenshotTranslationHotkey: Bool {
        defaults.object(forKey: "screenshotTranslationHotkeyKeyCode") != nil
    }

    static func clearScreenshotTranslationHotkey() {
        defaults.removeObject(forKey: "screenshotTranslationHotkeyKeyCode")
        defaults.removeObject(forKey: "screenshotTranslationHotkeyModifiers")
    }

    static var recordHotkeyKeyCode: Int {
        get { defaults.integer(forKey: "recordHotkeyKeyCode") }
        set { defaults.set(newValue, forKey: "recordHotkeyKeyCode") }
    }

    static var recordHotkeyModifiers: Int {
        get { defaults.integer(forKey: "recordHotkeyModifiers") }
        set { defaults.set(newValue, forKey: "recordHotkeyModifiers") }
    }

    static var hasCustomRecordHotkey: Bool {
        defaults.object(forKey: "recordHotkeyKeyCode") != nil
    }

    static func clearRecordHotkey() {
        defaults.removeObject(forKey: "recordHotkeyKeyCode")
        defaults.removeObject(forKey: "recordHotkeyModifiers")
    }

    static var imageMergeHotkeyKeyCode: Int {
        get { defaults.integer(forKey: "imageMergeHotkeyKeyCode") }
        set { defaults.set(newValue, forKey: "imageMergeHotkeyKeyCode") }
    }

    static var imageMergeHotkeyModifiers: Int {
        get { defaults.integer(forKey: "imageMergeHotkeyModifiers") }
        set { defaults.set(newValue, forKey: "imageMergeHotkeyModifiers") }
    }

    static var hasCustomImageMergeHotkey: Bool {
        defaults.object(forKey: "imageMergeHotkeyKeyCode") != nil
    }

    static func clearImageMergeHotkey() {
        defaults.removeObject(forKey: "imageMergeHotkeyKeyCode")
        defaults.removeObject(forKey: "imageMergeHotkeyModifiers")
    }

    // Custom file upload shortcut. This is a global Carbon hotkey with
    // no default so users can choose a combination that fits their workflow.
    static var finderUploadHotkeyKeyCode: Int {
        get { defaults.integer(forKey: "finderUploadHotkeyKeyCode") }
        set { defaults.set(newValue, forKey: "finderUploadHotkeyKeyCode") }
    }

    static var finderUploadHotkeyModifiers: Int {
        get { defaults.integer(forKey: "finderUploadHotkeyModifiers") }
        set { defaults.set(newValue, forKey: "finderUploadHotkeyModifiers") }
    }

    static var hasCustomFinderUploadHotkey: Bool {
        defaults.object(forKey: "finderUploadHotkeyKeyCode") != nil
    }

    static func clearFinderUploadHotkey() {
        defaults.removeObject(forKey: "finderUploadHotkeyKeyCode")
        defaults.removeObject(forKey: "finderUploadHotkeyModifiers")
    }

    static var fullScreenScreenshotHotkeyKeyCode: Int {
        get { defaults.integer(forKey: "fullScreenScreenshotHotkeyKeyCode") }
        set { defaults.set(newValue, forKey: "fullScreenScreenshotHotkeyKeyCode") }
    }

    static var fullScreenScreenshotHotkeyModifiers: Int {
        get { defaults.integer(forKey: "fullScreenScreenshotHotkeyModifiers") }
        set { defaults.set(newValue, forKey: "fullScreenScreenshotHotkeyModifiers") }
    }

    static var hasCustomFullScreenScreenshotHotkey: Bool {
        defaults.object(forKey: "fullScreenScreenshotHotkeyKeyCode") != nil
    }

    static func clearFullScreenScreenshotHotkey() {
        defaults.removeObject(forKey: "fullScreenScreenshotHotkeyKeyCode")
        defaults.removeObject(forKey: "fullScreenScreenshotHotkeyModifiers")
    }

    static var colorPickerHotkeyKeyCode: Int {
        get { defaults.integer(forKey: "colorPickerHotkeyKeyCode") }
        set { defaults.set(newValue, forKey: "colorPickerHotkeyKeyCode") }
    }

    static var colorPickerHotkeyModifiers: Int {
        get { defaults.integer(forKey: "colorPickerHotkeyModifiers") }
        set { defaults.set(newValue, forKey: "colorPickerHotkeyModifiers") }
    }

    static var hasCustomColorPickerHotkey: Bool {
        defaults.object(forKey: "colorPickerHotkeyKeyCode") != nil
    }

    static func clearColorPickerHotkey() {
        defaults.removeObject(forKey: "colorPickerHotkeyKeyCode")
        defaults.removeObject(forKey: "colorPickerHotkeyModifiers")
    }
}

#endif
