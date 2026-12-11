#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
//  Adapted from capcap (https://github.com/realskyrin/capcap) — MIT License
//  Copyright (c) 2026 realskyrin
//  自 SCDefaults.swift 拆分（扩展文件）。
import Foundation

extension SCDefaults {
    static var penColor: Int {
        get {
            let val = defaults.integer(forKey: "penColor")
            return val == 0 ? 0xFF0000 : val
        }
        set {
            defaults.set(newValue, forKey: "penColor")
        }
    }

    static var penWidth: Double {
        get {
            let val = defaults.double(forKey: "penWidth")
            return val > 0 ? val : 3.0
        }
        set {
            defaults.set(newValue, forKey: "penWidth")
        }
    }

    static var lastEditorColorHex: String? {
        get {
            normalizedHexColor(defaults.string(forKey: "lastEditorColorHex"))
        }
        set {
            if let normalized = normalizedHexColor(newValue) {
                defaults.set(normalized, forKey: "lastEditorColorHex")
            } else {
                defaults.removeObject(forKey: "lastEditorColorHex")
            }
        }
    }

    static var lastEditorLineWidth: Double {
        get {
            if defaults.object(forKey: "lastEditorLineWidth") == nil {
                return 4.0
            }
            return clampedEditorLineWidth(defaults.double(forKey: "lastEditorLineWidth"))
        }
        set {
            defaults.set(clampedEditorLineWidth(newValue), forKey: "lastEditorLineWidth")
        }
    }

    static var lastNumberSize: Double {
        get {
            guard defaults.object(forKey: "lastNumberSize") != nil else {
                return numberSizeDefault
            }
            return clampedNumberSize(defaults.double(forKey: "lastNumberSize"))
        }
        set {
            defaults.set(clampedNumberSize(newValue), forKey: "lastNumberSize")
        }
    }

    static var lastMarkerColorHex: String? {
        get {
            normalizedHexColor(defaults.string(forKey: "lastMarkerColorHex"))
        }
        set {
            if let normalized = normalizedHexColor(newValue) {
                defaults.set(normalized, forKey: "lastMarkerColorHex")
            } else {
                defaults.removeObject(forKey: "lastMarkerColorHex")
            }
        }
    }

    static var lastMarkerLineWidth: Double {
        get {
            if defaults.object(forKey: "lastMarkerLineWidth") == nil {
                return 5.0
            }
            return clampedMarkerLineWidth(defaults.double(forKey: "lastMarkerLineWidth"))
        }
        set {
            defaults.set(clampedMarkerLineWidth(newValue), forKey: "lastMarkerLineWidth")
        }
    }

    static var mosaicBlockSize: Double {
        get {
            let val = defaults.double(forKey: "mosaicBlockSize")
            guard val > 0 else { return 12.0 }
            return min(max(val, mosaicBlockSizeMin), mosaicBlockSizeMax)
        }
        set {
            defaults.set(min(max(newValue, mosaicBlockSizeMin), mosaicBlockSizeMax), forKey: "mosaicBlockSize")
        }
    }

    static var mosaicStyle: MosaicStyle {
        get { MosaicStyle(rawValue: defaults.string(forKey: "mosaicStyle") ?? "") ?? .pixelate }
        set { defaults.set(newValue.rawValue, forKey: "mosaicStyle") }
    }

    static var mosaicBlurRadius: Double {
        get {
            guard defaults.object(forKey: "mosaicBlurRadius") != nil else { return 12 }
            return normalizedMosaicBlurRadius(defaults.double(forKey: "mosaicBlurRadius"))
        }
        set { defaults.set(normalizedMosaicBlurRadius(newValue), forKey: "mosaicBlurRadius") }
    }

    static func normalizedMosaicBlurRadius(_ value: Double) -> Double {
        value.isFinite ? min(max(value, mosaicBlurRadiusMin), mosaicBlurRadiusMax) : 12
    }

    static var lastTextFontSize: Double {
        get {
            if defaults.object(forKey: "lastTextFontSize") == nil {
                return 20
            }
            let val = defaults.double(forKey: "lastTextFontSize")
            return min(max(val, textFontSizeMin), textFontSizeMax)
        }
        set {
            defaults.set(min(max(newValue, textFontSizeMin), textFontSizeMax), forKey: "lastTextFontSize")
        }
    }

    /// Last font family selected in the editor's font picker, reused for new text annotations
    /// Normalized at the persistence boundary: a family that is no longer
    /// installed reads back as nil, i.e. the system bold default.
    static var textFontName: String? {
        get {
            guard let name = defaults.string(forKey: "textFontName"), !name.isEmpty else {
                return nil
            }
            return FontCatalog.isInstalled(name) ? name : nil
        }
        set {
            if let newValue, !newValue.isEmpty {
                defaults.set(newValue, forKey: "textFontName")
            } else {
                defaults.removeObject(forKey: "textFontName")
            }
        }
    }

    /// Whether the text tool's outline checkbox was last left on.
    static var lastTextStroke: Bool {
        get { defaults.bool(forKey: "lastTextStroke") }
        set { defaults.set(newValue, forKey: "lastTextStroke") }
    }

    /// Whether the text tool's callout checkbox was last left on.
    static var lastTextCallout: Bool {
        get { defaults.bool(forKey: "lastTextCallout") }
        set { defaults.set(newValue, forKey: "lastTextCallout") }
    }

    /// Last rectangle/ellipse fill mode. Migrates the previous checkbox
    /// preference by treating its "on" state as the old opaque fill.
    static var lastShapeFillMode: ShapeFillMode {
        get {
            guard let raw = defaults.string(forKey: "lastShapeFillMode"),
                  let mode = ShapeFillMode(rawValue: raw) else {
                return defaults.bool(forKey: "lastShapeFill") ? .opaque : .none
            }
            return mode
        }
        set {
            defaults.set(newValue.rawValue, forKey: "lastShapeFillMode")
            defaults.set(newValue.isFilled, forKey: "lastShapeFill")
        }
    }

    static var lastShapeStrokeStyle: ShapeStrokeStyle {
        get {
            guard let raw = defaults.string(forKey: "lastShapeStrokeStyle"),
                  let style = ShapeStrokeStyle(rawValue: raw) else {
                return .standard
            }
            return style
        }
        set {
            defaults.set(newValue.rawValue, forKey: "lastShapeStrokeStyle")
        }
    }

    /// Whether the rectangle/ellipse tool's legacy fill checkbox was last left on.
    static var lastShapeFill: Bool {
        get { lastShapeFillMode.isFilled }
        set { lastShapeFillMode = newValue ? .opaque : .none }
    }

    static var lastArrowStyle: ArrowStyle {
        get {
            guard let raw = defaults.string(forKey: "lastArrowStyle"),
                  let style = ArrowStyle(rawValue: raw) else {
                return .tapered
            }
            return style
        }
        set {
            defaults.set(newValue.rawValue, forKey: "lastArrowStyle")
        }
    }

    static var lastPickedColorHex: String? {
        get {
            guard historyCacheEnabled else { return nil }
            return normalizedHexColor(defaults.string(forKey: "lastPickedColorHex"))
        }
        set {
            if let normalized = normalizedHexColor(newValue) {
                defaults.set(normalized, forKey: "lastPickedColorHex")
            } else {
                defaults.removeObject(forKey: "lastPickedColorHex")
            }
        }
    }

    static var recentEmojis: [String] {
        get {
            normalizedEmojiList(defaults.stringArray(forKey: "recentEmojis") ?? [])
        }
        set {
            let normalized = normalizedEmojiList(newValue)
            if normalized.isEmpty {
                defaults.removeObject(forKey: "recentEmojis")
            } else {
                defaults.set(normalized, forKey: "recentEmojis")
            }
        }
    }

    static func normalizedEmojiList(_ values: [String]) -> [String] {
        var result: [String] = []
        for value in values {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !result.contains(trimmed) else { continue }
            result.append(trimmed)
            if result.count == 10 { break }
        }
        return result
    }

    static func normalizedHexColor(_ hex: String?) -> String? {
        guard var trimmed = hex?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() else {
            return nil
        }
        if trimmed.hasPrefix("#") { trimmed.removeFirst() }
        guard trimmed.count == 6, UInt32(trimmed, radix: 16) != nil else { return nil }
        return "#\(trimmed)"
    }

    static func clampedEditorLineWidth(_ width: Double) -> Double {
        min(max(width, editorLineWidthMin), editorLineWidthMax)
    }

    static func clampedNumberSize(_ size: Double) -> Double {
        min(max(size, numberSizeMin), numberSizeMax)
    }

    static func clampedMarkerLineWidth(_ width: Double) -> Double {
        min(max(width, editorLineWidthMin), markerLineWidthMax)
    }

    static func clampedUnitInterval(_ value: Double) -> Double {
        min(1, max(0, value))
    }

    static func normalizedMagnifierLensPanelMagnifiedSize(_ value: Int) -> Int {
        switch value {
        case 96, 144, 192:
            return value
        default:
            return 144
        }
    }

    static func normalizedMagnifierLensPanelMagnification(_ value: Double) -> Double {
        guard value.isFinite else { return 4.0 }
        return min(16.0, max(1.0, value))
    }

    static var lastBeautifyPresetID: String? {
        get { defaults.string(forKey: "lastBeautifyPresetID") }
        set { defaults.set(newValue, forKey: "lastBeautifyPresetID") }
    }

    static var beautifyToolbarPresetIDs: [String] {
        get {
            normalizedUniqueStringList(
                defaults.stringArray(forKey: "beautifyToolbarPresetIDs") ?? [],
                limit: 8
            )
        }
        set {
            let normalized = normalizedUniqueStringList(newValue, limit: 8)
            if normalized.isEmpty {
                defaults.removeObject(forKey: "beautifyToolbarPresetIDs")
            } else {
                defaults.set(normalized, forKey: "beautifyToolbarPresetIDs")
            }
        }
    }

    static var lastBeautifyShadowSize: Double {
        get {
            // Preserve the old slider position once, without sharing any state
            // with the window-capture projection preferences.
            if defaults.object(forKey: "lastBeautifyShadowSize") == nil {
                let legacy = defaults.object(forKey: "lastBeautifyPadding") as? NSNumber
                let size = BeautifyRenderer.normalizedShadowSize(
                    CGFloat(legacy?.doubleValue ?? Double(BeautifyRenderer.shadowSizeDefault))
                )
                defaults.set(Double(size), forKey: "lastBeautifyShadowSize")
            }
            return Double(BeautifyRenderer.normalizedShadowSize(
                CGFloat(defaults.double(forKey: "lastBeautifyShadowSize"))
            ))
        }
        set {
            defaults.set(
                Double(BeautifyRenderer.normalizedShadowSize(CGFloat(newValue))),
                forKey: "lastBeautifyShadowSize"
            )
        }
    }

    static func normalizedUniqueStringList(_ values: [String], limit: Int) -> [String] {
        var result: [String] = []
        for value in values {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !result.contains(trimmed) else { continue }
            result.append(trimmed)
            if result.count == limit { break }
        }
        return result
    }

    /// The user's last explicit beautify toggle, independent of temporary editor state
    static var lastBeautifyEnabled: Bool {
        get {
            if defaults.object(forKey: "lastBeautifyEnabled") == nil {
                defaults.set(defaults.bool(forKey: "beautifyAutoEnabled"), forKey: "lastBeautifyEnabled")
                defaults.removeObject(forKey: "beautifyAutoEnabled")
            }
            return defaults.bool(forKey: "lastBeautifyEnabled")
        }
        set {
            defaults.set(newValue, forKey: "lastBeautifyEnabled")
            defaults.removeObject(forKey: "beautifyAutoEnabled")
        }
    }

    static var historyCacheEnabled: Bool {
        get {
            if defaults.object(forKey: "historyCacheEnabled") == nil {
                return true
            }
            return defaults.bool(forKey: "historyCacheEnabled")
        }
        set {
            let oldValue = historyCacheEnabled
            defaults.set(newValue, forKey: "historyCacheEnabled")
            if !newValue {
                lastPickedColorHex = nil
            }
            if oldValue != newValue {
                NotificationCenter.default.post(name: .historyCacheEnabledDidChange, object: nil)
            }
        }
    }

    /// Background color used in dark mode (when `magnifierLensPanelFollowSystemAppearance` is on).
    /// Stored as 0–1 RGBA components. Default: black with 80% alpha.
    static var magnifierLensPanelDarkBackgroundRed: Double {
        get { defaults.object(forKey: "magnifierLensPanelDarkBackgroundRed") == nil ? 0 : defaults.double(forKey: "magnifierLensPanelDarkBackgroundRed") }
        set { defaults.set(clampedUnitInterval(newValue), forKey: "magnifierLensPanelDarkBackgroundRed") }
    }

    static var magnifierLensPanelDarkBackgroundGreen: Double {
        get { defaults.object(forKey: "magnifierLensPanelDarkBackgroundGreen") == nil ? 0 : defaults.double(forKey: "magnifierLensPanelDarkBackgroundGreen") }
        set { defaults.set(clampedUnitInterval(newValue), forKey: "magnifierLensPanelDarkBackgroundGreen") }
    }

    static var magnifierLensPanelDarkBackgroundBlue: Double {
        get { defaults.object(forKey: "magnifierLensPanelDarkBackgroundBlue") == nil ? 0 : defaults.double(forKey: "magnifierLensPanelDarkBackgroundBlue") }
        set { defaults.set(clampedUnitInterval(newValue), forKey: "magnifierLensPanelDarkBackgroundBlue") }
    }

    static var magnifierLensPanelDarkBackgroundAlpha: Double {
        get { defaults.object(forKey: "magnifierLensPanelDarkBackgroundAlpha") == nil ? 0.80 : defaults.double(forKey: "magnifierLensPanelDarkBackgroundAlpha") }
        set { defaults.set(clampedUnitInterval(newValue), forKey: "magnifierLensPanelDarkBackgroundAlpha") }
    }

    /// Background color used in light mode (when `magnifierLensPanelFollowSystemAppearance` is on).
    /// Stored as 0–1 RGBA components. Default: white with 80% alpha.
    static var magnifierLensPanelLightBackgroundRed: Double {
        get { defaults.object(forKey: "magnifierLensPanelLightBackgroundRed") == nil ? 1 : defaults.double(forKey: "magnifierLensPanelLightBackgroundRed") }
        set { defaults.set(clampedUnitInterval(newValue), forKey: "magnifierLensPanelLightBackgroundRed") }
    }

    static var magnifierLensPanelLightBackgroundGreen: Double {
        get { defaults.object(forKey: "magnifierLensPanelLightBackgroundGreen") == nil ? 1 : defaults.double(forKey: "magnifierLensPanelLightBackgroundGreen") }
        set { defaults.set(clampedUnitInterval(newValue), forKey: "magnifierLensPanelLightBackgroundGreen") }
    }

    static var magnifierLensPanelLightBackgroundBlue: Double {
        get { defaults.object(forKey: "magnifierLensPanelLightBackgroundBlue") == nil ? 1 : defaults.double(forKey: "magnifierLensPanelLightBackgroundBlue") }
        set { defaults.set(clampedUnitInterval(newValue), forKey: "magnifierLensPanelLightBackgroundBlue") }
    }

    static var magnifierLensPanelLightBackgroundAlpha: Double {
        get { defaults.object(forKey: "magnifierLensPanelLightBackgroundAlpha") == nil ? 0.80 : defaults.double(forKey: "magnifierLensPanelLightBackgroundAlpha") }
        set { defaults.set(clampedUnitInterval(newValue), forKey: "magnifierLensPanelLightBackgroundAlpha") }
    }

    /// When `true`, the lens picks the dark/light background color based on the
    /// current macOS appearance. When `false`, the dark color is always used.
    static var magnifierLensPanelFollowSystemAppearance: Bool {
        get {
            if defaults.object(forKey: "magnifierLensPanelFollowSystemAppearance") == nil {
                return true
            }
            return defaults.bool(forKey: "magnifierLensPanelFollowSystemAppearance")
        }
        set {
            defaults.set(newValue, forKey: "magnifierLensPanelFollowSystemAppearance")
        }
    }

    /// Side length (in points) of the magnified area. One of 96, 144, 192.
    static var magnifierLensPanelMagnifiedSize: Int {
        get {
            if defaults.object(forKey: "magnifierLensPanelMagnifiedSize") == nil {
                return 144
            }
            return normalizedMagnifierLensPanelMagnifiedSize(defaults.integer(forKey: "magnifierLensPanelMagnifiedSize"))
        }
        set {
            defaults.set(normalizedMagnifierLensPanelMagnifiedSize(newValue), forKey: "magnifierLensPanelMagnifiedSize")
        }
    }

    /// Magnification factor for the lens. Controls how many source pixels are
    /// sampled: source region = magnified display size / magnification.
    /// Higher values = tighter zoom (smaller source region). Default 4×,
    /// clamped to 1×...16× for hidden UserDefaults overrides.
    static var magnifierLensPanelMagnification: Double {
        get {
            if defaults.object(forKey: "magnifierLensPanelMagnification") == nil {
                return 4.0
            }
            return normalizedMagnifierLensPanelMagnification(
                defaults.double(forKey: "magnifierLensPanelMagnification")
            )
        }
        set {
            defaults.set(
                normalizedMagnifierLensPanelMagnification(newValue),
                forKey: "magnifierLensPanelMagnification"
            )
        }
    }

    /// Horizontal offset (in points) between the cursor and the panel's left edge.
    static var magnifierLensPanelOffsetX: Double {
        get {
            if defaults.object(forKey: "magnifierLensPanelOffsetX") == nil {
                return 15
            }
            return defaults.double(forKey: "magnifierLensPanelOffsetX")
        }
        set {
            defaults.set(newValue, forKey: "magnifierLensPanelOffsetX")
        }
    }

    /// Vertical offset (in points) between the cursor and the panel's top edge
    /// when the panel sits below the cursor.
    static var magnifierLensPanelOffsetY: Double {
        get {
            if defaults.object(forKey: "magnifierLensPanelOffsetY") == nil {
                return 15
            }
            return defaults.double(forKey: "magnifierLensPanelOffsetY")
        }
        set {
            defaults.set(newValue, forKey: "magnifierLensPanelOffsetY")
        }
    }

    /// Whether to show the "Press ⌘+C to copy color" hint row in the lens.
    static var magnifierLensPanelShowCopyHint: Bool {
        get {
            if defaults.object(forKey: "magnifierLensPanelShowCopyHint") == nil {
                return true
            }
            return defaults.bool(forKey: "magnifierLensPanelShowCopyHint")
        }
        set {
            defaults.set(newValue, forKey: "magnifierLensPanelShowCopyHint")
        }
    }

    /// Whether to show the "Press F to switch color format" hint row in the lens.
    /// The stored key keeps its original name for preference compatibility.
    static var magnifierLensPanelShowFormatHint: Bool {
        get {
            if defaults.object(forKey: "magnifierLensPanelShowShiftHint") == nil {
                return true
            }
            return defaults.bool(forKey: "magnifierLensPanelShowShiftHint")
        }
        set {
            defaults.set(newValue, forKey: "magnifierLensPanelShowShiftHint")
        }
    }

    /// Coordinate mode for the lens display: `.points` shows AppKit
    /// screen-point coordinates (default); `.pixels` shows physical
    /// CGImage pixel coordinates matching the snapshot resolution.
    enum MagnifierLensPanelCoordinateMode: String {
        case points
        case pixels
    }

    static var magnifierLensPanelCoordinateMode: MagnifierLensPanelCoordinateMode {
        get {
            guard let raw = defaults.string(forKey: "magnifierLensPanelCoordinateMode"),
                  let mode = MagnifierLensPanelCoordinateMode(rawValue: raw) else {
                return .pixels
            }
            return mode
        }
        set {
            defaults.set(newValue.rawValue, forKey: "magnifierLensPanelCoordinateMode")
        }
    }

    /// Crosshair colour — RGBA components stored as 0–1 doubles.
    /// Default: #A8BDFC at 65% alpha.
    static var magnifierLensPanelCrosshairRed: Double {
        get { defaults.object(forKey: "magnifierLensPanelCrosshairRed") == nil ? 0xA8 / 255.0 : defaults.double(forKey: "magnifierLensPanelCrosshairRed") }
        set { defaults.set(clampedUnitInterval(newValue), forKey: "magnifierLensPanelCrosshairRed") }
    }

    static var magnifierLensPanelCrosshairGreen: Double {
        get { defaults.object(forKey: "magnifierLensPanelCrosshairGreen") == nil ? 0xBD / 255.0 : defaults.double(forKey: "magnifierLensPanelCrosshairGreen") }
        set { defaults.set(clampedUnitInterval(newValue), forKey: "magnifierLensPanelCrosshairGreen") }
    }

    static var magnifierLensPanelCrosshairBlue: Double {
        get { defaults.object(forKey: "magnifierLensPanelCrosshairBlue") == nil ? 0xFC / 255.0 : defaults.double(forKey: "magnifierLensPanelCrosshairBlue") }
        set { defaults.set(clampedUnitInterval(newValue), forKey: "magnifierLensPanelCrosshairBlue") }
    }

    static var magnifierLensPanelCrosshairAlpha: Double {
        get { defaults.object(forKey: "magnifierLensPanelCrosshairAlpha") == nil ? 0.65 : defaults.double(forKey: "magnifierLensPanelCrosshairAlpha") }
        set { defaults.set(clampedUnitInterval(newValue), forKey: "magnifierLensPanelCrosshairAlpha") }
    }

    /// Crosshair line width in points. Default 6, clamped to 1–30.
    static var magnifierLensPanelCrosshairWidth: Double {
        get {
            if defaults.object(forKey: "magnifierLensPanelCrosshairWidth") == nil { return 6 }
            return defaults.double(forKey: "magnifierLensPanelCrosshairWidth")
        }
        set { defaults.set(min(30, max(1, newValue)), forKey: "magnifierLensPanelCrosshairWidth") }
    }

    static var clipboardTextCacheEnabled: Bool {
        get {
            if defaults.object(forKey: "clipboardTextCacheEnabled") == nil {
                return false
            }
            return defaults.bool(forKey: "clipboardTextCacheEnabled")
        }
        set {
            let oldValue = clipboardTextCacheEnabled
            defaults.set(newValue, forKey: "clipboardTextCacheEnabled")
            if oldValue != newValue {
                NotificationCenter.default.post(name: .clipboardTextCacheEnabledDidChange, object: nil)
            }
        }
    }

    static var clipboardTextHistoryLimit: Int {
        get {
            if defaults.object(forKey: "clipboardTextHistoryLimit") == nil {
                return 100
            }
            let value = defaults.integer(forKey: "clipboardTextHistoryLimit")
            return normalizedClipboardTextHistoryLimit(value)
        }
        set {
            defaults.set(
                normalizedClipboardTextHistoryLimit(newValue),
                forKey: "clipboardTextHistoryLimit"
            )
            NotificationCenter.default.post(name: .clipboardTextHistoryLimitDidChange, object: nil)
        }
    }

    static var isHistoryCacheAvailable: Bool {
        historyCacheEnabled || clipboardTextCacheEnabled || false // capcap 截图历史库未移植
    }

    static var countdownSeconds: Int {
        get {
            if defaults.object(forKey: "countdownSeconds") == nil {
                return countdownSecondsMin
            }
            let val = defaults.integer(forKey: "countdownSeconds")
            return min(max(val, countdownSecondsMin), countdownSecondsMax)
        }
        set {
            let clamped = min(max(newValue, countdownSecondsMin), countdownSecondsMax)
            defaults.set(clamped, forKey: "countdownSeconds")
        }
    }

    static var historyCacheLimit: Int {
        get {
            if defaults.object(forKey: "historyCacheLimit") == nil {
                return 10
            }
            let val = defaults.integer(forKey: "historyCacheLimit")
            return normalizedHistoryCacheLimit(val)
        }
        set {
            defaults.set(normalizedHistoryCacheLimit(newValue), forKey: "historyCacheLimit")
            NotificationCenter.default.post(name: .historyCacheLimitDidChange, object: nil)
        }
    }

    static func normalizedHistoryCacheLimit(_ value: Int) -> Int {
        let clamped = min(max(value, historyCacheMin), historyCacheMax)
        let offset = clamped - historyCacheMin
        let snapped = historyCacheMin + ((offset + historyCacheStep / 2) / historyCacheStep) * historyCacheStep
        return min(max(snapped, historyCacheMin), historyCacheMax)
    }

    static func normalizedClipboardTextHistoryLimit(_ value: Int) -> Int {
        let clamped = min(max(value, clipboardTextHistoryLimitMin), clipboardTextHistoryLimitMax)
        let offset = clamped - clipboardTextHistoryLimitMin
        let snapped = clipboardTextHistoryLimitMin
            + ((offset + clipboardTextHistoryLimitStep / 2) / clipboardTextHistoryLimitStep)
            * clipboardTextHistoryLimitStep
        return min(max(snapped, clipboardTextHistoryLimitMin), clipboardTextHistoryLimitMax)
    }

    enum HistoryNotchTriggerMode: String, CaseIterable {
        case hover
        case click

        var localizedTitle: String {
            switch self {
            case .hover: return L10n.historyNotchTriggerHover
            case .click: return L10n.historyNotchTriggerClick
            }
        }
    }

    static var historyNotchTriggerMode: HistoryNotchTriggerMode {
        get {
            HistoryNotchTriggerMode(rawValue: defaults.string(forKey: "historyNotchTriggerMode") ?? "") ?? .hover
        }
        set { defaults.set(newValue.rawValue, forKey: "historyNotchTriggerMode") }
    }

    static var historyPanelDialogEnabled: Bool {
        get {
            historyPanelDisplayMode == .dialog
        }
        set {
            if newValue {
                setHistoryPanelDisplayMode(.dialog)
            }
        }
    }

    static var historyPanelNotchEnabled: Bool {
        get {
            historyPanelDisplayMode == .notch
        }
        set {
            if newValue {
                setHistoryPanelDisplayMode(historyPanelNotchAvailable ? .notch : .dialog)
            }
        }
    }

    static var historyPanelNotchAvailable: Bool {
        DisplayCapabilities.supportsHistoryPanelNotch
    }

    enum HistoryPanelDisplayMode {
        case dialog
        case notch
    }

    static var historyPanelDisplayMode: HistoryPanelDisplayMode {
        let hasDialog = defaults.object(forKey: "historyPanelDialogEnabled") != nil
        let hasNotch = defaults.object(forKey: "historyPanelNotchEnabled") != nil
        guard hasDialog || hasNotch else {
            return historyPanelNotchAvailable ? .notch : .dialog
        }

        let dialog = hasDialog ? defaults.bool(forKey: "historyPanelDialogEnabled") : false
        let notch = hasNotch ? defaults.bool(forKey: "historyPanelNotchEnabled") : false
        if dialog { return .dialog }
        if notch, historyPanelNotchAvailable { return .notch }
        return .dialog
    }

    static func setHistoryPanelDisplayMode(_ mode: HistoryPanelDisplayMode) {
        let mode = mode == .notch && !historyPanelNotchAvailable ? .dialog : mode
        let oldMode = historyPanelDisplayMode
        defaults.set(mode == .dialog, forKey: "historyPanelDialogEnabled")
        defaults.set(mode == .notch, forKey: "historyPanelNotchEnabled")
        if oldMode != mode {
            NotificationCenter.default.post(name: .historyPanelDisplayModesDidChange, object: nil)
        }
    }

    static var showMenuBar: Bool {
        get {
            if defaults.object(forKey: "showMenuBar") == nil {
                return true
            }
            return defaults.bool(forKey: "showMenuBar")
        }
        set {
            defaults.set(newValue, forKey: "showMenuBar")
        }
    }

    /// Whether the "copied to clipboard" toast is shown after a successful
    /// image copy (screenshot confirmation, history, pin, and merge copies).
    /// Error toasts are unaffected.
    static var showCopyToast: Bool {
        get {
            if defaults.object(forKey: "showCopyToast") == nil {
                return true
            }
            return defaults.bool(forKey: "showCopyToast")
        }
        set {
            defaults.set(newValue, forKey: "showCopyToast")
        }
    }

    static var pinAcrossSpaces: Bool {
        get { defaults.bool(forKey: "pinAcrossSpaces") }
        set { defaults.set(newValue, forKey: "pinAcrossSpaces") }
    }

    // Window-capture drop shadow. When enabled, single-window screenshots get
    // rounded corners and a macOS-style drop shadow in the final output.
    // Rounded corners are always applied to window captures; this toggle only
    // governs the shadow.

    static var windowShadowEnabled: Bool {
        get {
            if defaults.object(forKey: "windowShadowEnabled") == nil {
                return true
            }
            return defaults.bool(forKey: "windowShadowEnabled")
        }
        set {
            defaults.set(newValue, forKey: "windowShadowEnabled")
        }
    }

    static var windowShadowSize: Double {
        get {
            if defaults.object(forKey: "windowShadowSize") == nil {
                return 22
            }
            let val = defaults.double(forKey: "windowShadowSize")
            return min(max(val, windowShadowSizeMin), windowShadowSizeMax)
        }
        set {
            defaults.set(min(max(newValue, windowShadowSizeMin), windowShadowSizeMax), forKey: "windowShadowSize")
        }
    }

    static var language: AppLanguage {
        get {
            // 显式指定语言时优先生效（例如测试传入 -appLanguage en）；默认使用简体中文，保持全应用菜单一致。
            if let raw = defaults.string(forKey: "appLanguage"),
               let lang = AppLanguage(rawValue: raw) {
                return lang
            }
            return .zh
        }
        set {
            let old = language
            defaults.set(newValue.rawValue, forKey: "appLanguage")
            if newValue != old {
                NotificationCenter.default.post(name: .languageDidChange, object: nil)
            }
        }
    }
}

#endif
