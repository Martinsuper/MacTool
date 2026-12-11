#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
//  Adapted from capcap (https://github.com/realskyrin/capcap) — MIT License
//  Copyright (c) 2026 realskyrin
//  自 SCDefaults.swift 拆分（扩展文件）。
import Foundation

extension SCDefaults {
    static var imageMergeTemplate: ImageMergeTemplate {
        get {
            let rawValue = defaults.integer(forKey: "imageMergeTemplate")
            return ImageMergeTemplate(rawValue: rawValue) ?? .horizontal
        }
        set {
            defaults.set(newValue.rawValue, forKey: "imageMergeTemplate")
        }
    }

    static var imageMergeSpacing: Double {
        get {
            if defaults.object(forKey: "imageMergeSpacing") == nil {
                return 12
            }
            return min(max(defaults.double(forKey: "imageMergeSpacing"), 0), 80)
        }
        set {
            defaults.set(min(max(newValue.rounded(), 0), 80), forKey: "imageMergeSpacing")
        }
    }

    static var imageMergeMargin: Double {
        get {
            if defaults.object(forKey: "imageMergeMargin") == nil {
                return 24
            }
            return min(max(defaults.double(forKey: "imageMergeMargin"), 0), 120)
        }
        set {
            defaults.set(min(max(newValue.rounded(), 0), 120), forKey: "imageMergeMargin")
        }
    }

    static var imageMergeCornerRadius: Double {
        get {
            if defaults.object(forKey: "imageMergeCornerRadius") == nil {
                return 0
            }
            return min(max(defaults.double(forKey: "imageMergeCornerRadius"), 0), 80)
        }
        set {
            defaults.set(min(max(newValue.rounded(), 0), 80), forKey: "imageMergeCornerRadius")
        }
    }

    static var imageMergeBackgroundIsSolid: Bool {
        get { defaults.bool(forKey: "imageMergeBackgroundIsSolid") }
        set { defaults.set(newValue, forKey: "imageMergeBackgroundIsSolid") }
    }

    static var imageMergeBackgroundColorHex: String {
        get {
            normalizedHexColor(defaults.string(forKey: "imageMergeBackgroundColorHex")) ?? "#FFFFFF"
        }
        set {
            defaults.set(normalizedHexColor(newValue) ?? "#FFFFFF", forKey: "imageMergeBackgroundColorHex")
        }
    }

    static var recordingSaveFormat: ScreenRecordingFormat {
        get {
            guard let raw = defaults.string(forKey: "recordingSaveFormat"),
                  let format = ScreenRecordingFormat(rawValue: raw)
            else {
                return .mp4
            }
            return format
        }
        set {
            defaults.set(newValue.rawValue, forKey: "recordingSaveFormat")
        }
    }

    static var recordingSavePreference: RecordingSavePreference {
        get {
            guard let raw = defaults.string(forKey: "recordingSavePreference"),
                  let preference = RecordingSavePreference(rawValue: raw)
            else {
                return .manual
            }
            return preference
        }
        set {
            defaults.set(newValue.rawValue, forKey: "recordingSavePreference")
        }
    }

    /// Whether the next recording should capture system audio (what the Mac is
    /// playing). Requires screen-recording permission (already needed for video)
    /// — no separate permission prompt for the user.
    static var recordingSystemAudioEnabled: Bool {
        get {
            if defaults.object(forKey: "recordingSystemAudioEnabled") == nil {
                return false
            }
            return defaults.bool(forKey: "recordingSystemAudioEnabled")
        }
        set {
            defaults.set(newValue, forKey: "recordingSystemAudioEnabled")
        }
    }

    /// Whether the next recording should capture microphone audio. Requires
    /// microphone permission; permission is requested lazily when the user
    /// first enables this toggle.
    static var recordingMicrophoneEnabled: Bool {
        get {
            if defaults.object(forKey: "recordingMicrophoneEnabled") == nil {
                return false
            }
            return defaults.bool(forKey: "recordingMicrophoneEnabled")
        }
        set {
            defaults.set(newValue, forKey: "recordingMicrophoneEnabled")
        }
    }

    /// UID of the CoreAudio input device used for microphone recording.
    /// nil means the system default input device. If the persisted device is
    /// unplugged at recording time, the system default is used instead.
    static var recordingMicrophoneDeviceUID: String? {
        get {
            defaults.string(forKey: "recordingMicrophoneDeviceUID")
        }
        set {
            defaults.set(newValue, forKey: "recordingMicrophoneDeviceUID")
        }
    }

    /// When true (default), screenshot "Save to file" shows a save panel.
    /// When false, screenshots write straight to `screenshotSaveDirectory`.
    static var askSaveLocation: Bool {
        get {
            if defaults.object(forKey: "askSaveLocation") == nil {
                return true
            }
            return defaults.bool(forKey: "askSaveLocation")
        }
        set {
            defaults.set(newValue, forKey: "askSaveLocation")
        }
    }

    static var autoRevealSavedFiles: Bool {
        get {
            if defaults.object(forKey: "autoRevealSavedFiles") == nil {
                return true
            }
            return defaults.bool(forKey: "autoRevealSavedFiles")
        }
        set {
            defaults.set(newValue, forKey: "autoRevealSavedFiles")
        }
    }

    static var defaultRecordingSaveDirectory: URL {
        defaultDocumentsDirectory.appendingPathComponent("record", isDirectory: true)
    }

    static var defaultScreenshotSaveDirectory: URL {
        defaultDocumentsDirectory.appendingPathComponent("screenshots", isDirectory: true)
    }

    static var recordingSaveDirectory: URL {
        get {
            normalizedDirectoryURL(
                defaults.string(forKey: "recordingSaveDirectory"),
                fallback: defaultRecordingSaveDirectory
            )
        }
        set {
            let normalized = newValue.standardizedFileURL
            let oldValue = recordingSaveDirectory
            defaults.set(normalized.path, forKey: "recordingSaveDirectory")
            if oldValue != normalized {
                NotificationCenter.default.post(name: .recordingSaveDirectoryDidChange, object: nil)
            }
        }
    }

    static var screenshotSaveDirectory: URL {
        get {
            normalizedDirectoryURL(
                defaults.string(forKey: "screenshotSaveDirectory"),
                fallback: defaultScreenshotSaveDirectory
            )
        }
        set {
            defaults.set(newValue.standardizedFileURL.path, forKey: "screenshotSaveDirectory")
        }
    }

    static var screenshotUploadQuality: ScreenshotImageQuality {
        get { screenshotQuality(forKey: "screenshotUploadQuality") }
        set { defaults.set(newValue.rawValue, forKey: "screenshotUploadQuality") }
    }

    static var screenshotSaveQuality: ScreenshotImageQuality {
        get { screenshotQuality(forKey: "screenshotSaveQuality") }
        set { defaults.set(newValue.rawValue, forKey: "screenshotSaveQuality") }
    }

    static var screenshotClipboardQuality: ScreenshotImageQuality {
        get { screenshotQuality(forKey: "screenshotClipboardQuality") }
        set { defaults.set(newValue.rawValue, forKey: "screenshotClipboardQuality") }
    }

    static func screenshotQuality(forKey key: String) -> ScreenshotImageQuality {
        guard let raw = defaults.string(forKey: key) else {
            return ScreenshotImageQuality.defaultValue
        }
        if raw == "balanced" || raw == "compact" {
            return .compressed
        }
        return ScreenshotImageQuality(rawValue: raw) ?? ScreenshotImageQuality.defaultValue
    }

    // 默认名带随机段：纯时间戳文件名可被按时间窗枚举猜出上传 URL。
    static var imageFilenameTemplate: String {
        get {
            normalizedFilenameTemplate(
                defaults.string(forKey: "imageFilenameTemplate"),
                fallback: defaultImageFilenameTemplate
            )
        }
        set {
            defaults.set(
                normalizedFilenameTemplate(newValue, fallback: defaultImageFilenameTemplate),
                forKey: "imageFilenameTemplate"
            )
        }
    }

    static var recordingFilenameTemplate: String {
        get {
            normalizedFilenameTemplate(
                defaults.string(forKey: "recordingFilenameTemplate"),
                fallback: defaultRecordingFilenameTemplate
            )
        }
        set {
            defaults.set(
                normalizedFilenameTemplate(newValue, fallback: defaultRecordingFilenameTemplate),
                forKey: "recordingFilenameTemplate"
            )
        }
    }

    static func normalizedFilenameTemplate(_ value: String?, fallback: String) -> String {
        let trimmed = (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallback : trimmed
    }

    static var defaultDocumentsDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Documents", isDirectory: true)
    }

    static func normalizedDirectoryURL(_ value: String?, fallback: URL) -> URL {
        let trimmed = (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return fallback.standardizedFileURL }
        let expanded = (trimmed as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
    }

    static func filenameSequenceValue(scope: String, dayStamp: String?, consume: Bool) -> Int {
        if let dayStamp {
            let counterKey = "filenameDailyCounter.\(scope)"
            let dayKey = "filenameDailyCounterDay.\(scope)"
            let currentDay = defaults.string(forKey: dayKey)
            let currentValue = currentDay == dayStamp ? defaults.integer(forKey: counterKey) : 0
            let nextValue = currentValue + 1
            if consume {
                defaults.set(dayStamp, forKey: dayKey)
                defaults.set(nextValue, forKey: counterKey)
            }
            return nextValue
        }

        let key = "filenameCounter.\(scope)"
        let nextValue = defaults.integer(forKey: key) + 1
        if consume {
            defaults.set(nextValue, forKey: key)
        }
        return nextValue
    }

    // Custom copy-to-clipboard hotkey used inside the editor overlay to
    // confirm the screenshot. When absent, the default is "double-tap ⌘",
    // detected via the global flag monitor (KeyMonitor) — see AppDelegate.
    // Unlike the screenshot and pin hotkeys this is matched locally against
    // keyDown events instead of registered as a Carbon global hotkey, so it
    // may be bare (no modifiers). Presence must be checked via
    // `hasCustomClipboardHotkey` since key code 0 (`A`) is a valid value.

    static func migrateLegacySaveHotkeyIfNeeded() {
        // capcap ≤ 1.x stored this same hotkey under "saveHotkey*". Migrate
        // once on first read so existing users don't lose their binding.
        let migratedKey = "clipboardHotkeyMigrated"
        guard !defaults.bool(forKey: migratedKey) else { return }
        defaults.set(true, forKey: migratedKey)
        guard defaults.object(forKey: "saveHotkeyKeyCode") != nil,
              defaults.object(forKey: "clipboardHotkeyKeyCode") == nil
        else { return }
        defaults.set(defaults.integer(forKey: "saveHotkeyKeyCode"), forKey: "clipboardHotkeyKeyCode")
        defaults.set(defaults.integer(forKey: "saveHotkeyModifiers"), forKey: "clipboardHotkeyModifiers")
        defaults.removeObject(forKey: "saveHotkeyKeyCode")
        defaults.removeObject(forKey: "saveHotkeyModifiers")
    }

    static var clipboardHotkeyKeyCode: Int {
        get {
            migrateLegacySaveHotkeyIfNeeded()
            return defaults.integer(forKey: "clipboardHotkeyKeyCode")
        }
        set { defaults.set(newValue, forKey: "clipboardHotkeyKeyCode") }
    }

    static var clipboardHotkeyModifiers: Int {
        get {
            migrateLegacySaveHotkeyIfNeeded()
            return defaults.integer(forKey: "clipboardHotkeyModifiers")
        }
        set { defaults.set(newValue, forKey: "clipboardHotkeyModifiers") }
    }

    static var hasCustomClipboardHotkey: Bool {
        migrateLegacySaveHotkeyIfNeeded()
        return defaults.object(forKey: "clipboardHotkeyKeyCode") != nil
    }

    static func clearClipboardHotkey() {
        defaults.removeObject(forKey: "clipboardHotkeyKeyCode")
        defaults.removeObject(forKey: "clipboardHotkeyModifiers")
    }

    // Custom save-to-file hotkey used inside the editor overlay to invoke
    // the configured-directory file save. When absent, defaults to ⌘S.
    // Matched locally against keyDown events, same as the clipboard hotkey.

    static var fileSaveHotkeyKeyCode: Int {
        get { defaults.integer(forKey: "fileSaveHotkeyKeyCode") }
        set { defaults.set(newValue, forKey: "fileSaveHotkeyKeyCode") }
    }

    static var fileSaveHotkeyModifiers: Int {
        get { defaults.integer(forKey: "fileSaveHotkeyModifiers") }
        set { defaults.set(newValue, forKey: "fileSaveHotkeyModifiers") }
    }

    static var hasCustomFileSaveHotkey: Bool {
        defaults.object(forKey: "fileSaveHotkeyKeyCode") != nil
    }

    static func clearFileSaveHotkey() {
        defaults.removeObject(forKey: "fileSaveHotkeyKeyCode")
        defaults.removeObject(forKey: "fileSaveHotkeyModifiers")
    }

    // History navigation hotkeys used inside the editor overlay. Defaults are
    // comma for previous and period for next. Like clipboard/save editor
    // hotkeys, bare keys are allowed because matching is local to the editor.

    static var previousHistoryImageHotkeyKeyCode: Int {
        get { defaults.integer(forKey: "previousHistoryImageHotkeyKeyCode") }
        set { defaults.set(newValue, forKey: "previousHistoryImageHotkeyKeyCode") }
    }

    static var previousHistoryImageHotkeyModifiers: Int {
        get { defaults.integer(forKey: "previousHistoryImageHotkeyModifiers") }
        set { defaults.set(newValue, forKey: "previousHistoryImageHotkeyModifiers") }
    }

    static var hasCustomPreviousHistoryImageHotkey: Bool {
        defaults.object(forKey: "previousHistoryImageHotkeyKeyCode") != nil
    }

    static func clearPreviousHistoryImageHotkey() {
        defaults.removeObject(forKey: "previousHistoryImageHotkeyKeyCode")
        defaults.removeObject(forKey: "previousHistoryImageHotkeyModifiers")
    }

    static var nextHistoryImageHotkeyKeyCode: Int {
        get { defaults.integer(forKey: "nextHistoryImageHotkeyKeyCode") }
        set { defaults.set(newValue, forKey: "nextHistoryImageHotkeyKeyCode") }
    }

    static var nextHistoryImageHotkeyModifiers: Int {
        get { defaults.integer(forKey: "nextHistoryImageHotkeyModifiers") }
        set { defaults.set(newValue, forKey: "nextHistoryImageHotkeyModifiers") }
    }

    static var hasCustomNextHistoryImageHotkey: Bool {
        defaults.object(forKey: "nextHistoryImageHotkeyKeyCode") != nil
    }

    static func clearNextHistoryImageHotkey() {
        defaults.removeObject(forKey: "nextHistoryImageHotkeyKeyCode")
        defaults.removeObject(forKey: "nextHistoryImageHotkeyModifiers")
    }

    // History panel shortcut. Defaults to unset; users can opt in from
    // Settings. The global hotkey opens the dialog mode when enabled, or the
    // notch mode when dialog mode is disabled.

    static var historyPanelHotkeyKeyCode: Int {
        get { defaults.integer(forKey: "historyPanelHotkeyKeyCode") }
        set { defaults.set(newValue, forKey: "historyPanelHotkeyKeyCode") }
    }

    static var historyPanelHotkeyModifiers: Int {
        get { defaults.integer(forKey: "historyPanelHotkeyModifiers") }
        set { defaults.set(newValue, forKey: "historyPanelHotkeyModifiers") }
    }

    static var hasCustomHistoryPanelHotkey: Bool {
        defaults.object(forKey: "historyPanelHotkeyKeyCode") != nil
    }

    static func clearHistoryPanelHotkey() {
        defaults.removeObject(forKey: "historyPanelHotkeyKeyCode")
        defaults.removeObject(forKey: "historyPanelHotkeyModifiers")
    }
}

#endif
