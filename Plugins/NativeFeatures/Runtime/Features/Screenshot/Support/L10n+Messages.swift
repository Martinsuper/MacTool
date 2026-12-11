#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
//  Adapted from capcap (https://github.com/realskyrin/capcap) — MIT License
//  Copyright (c) 2026 realskyrin
//  自 SCDefaults.swift 拆分（扩展文件）。
import Foundation

extension L10n {
    static var beautifyPresetCitrusGlow: String { s("beautifyPresetCitrusGlow") }
    static var beautifyPresetMidnight: String { s("beautifyPresetMidnight") }
    static var beautifyPresetCoralBloom: String { s("beautifyPresetCoralBloom") }
    static var beautifyPresetArcticIce: String { s("beautifyPresetArcticIce") }
    static var beautifyPresetSageCream: String { s("beautifyPresetSageCream") }
    static var beautifyPresetGraphite: String { s("beautifyPresetGraphite") }
    static var beautifyShadowSizeHint: String { s("beautifyShadowSizeHint") }

    // Text tool
    static var textStrokeEffect: String { s("textStrokeEffect") }
    static var textCalloutEffect: String { s("textCalloutEffect") }
    static var textFontLabel: String { s("textFontLabel") }
    static var textFontSystemDefault: String { s("textFontSystemDefault") }

    // Shape tool
    static var shapeFillEffect: String { s("shapeFillEffect") }
    static var shapeFillNone: String { s("shapeFillNone") }
    static var shapeFillOpaque: String { s("shapeFillOpaque") }
    static var shapeFillTranslucent: String { s("shapeFillTranslucent") }
    static var shapeStyleStandard: String { s("shapeStyleStandard") }
    static var shapeStyleRounded: String { s("shapeStyleRounded") }
    static var shapeStyleHandDrawn: String { s("shapeStyleHandDrawn") }
    static var arrowStyleTapered: String { s("arrowStyleTapered") }
    static var arrowStyleDoubleEnded: String { s("arrowStyleDoubleEnded") }
    static var arrowStyleLine: String { s("arrowStyleLine") }
    static var arrowStyleDotTail: String { s("arrowStyleDotTail") }

    // Insert tools
    static var insertImageFromClipboard: String { s("insertImageFromClipboard") }
    static var insertImageFromFile: String { s("insertImageFromFile") }
    static var insertImageChooseFile: String { s("insertImageChooseFile") }
    static var insertImageNoClipboardImage: String { s("insertImageNoClipboardImage") }
    static var imageImportFailed: String { s("imageImportFailed") }
    static var insertImageClipboardImportFailed: String { s("insertImageClipboardImportFailed") }
    static var imageImportInProgressWait: String { s("imageImportInProgressWait") }
    static var imageImportInProgressShort: String { s("imageImportInProgressShort") }
    static var pinBatchTitle: String { s("pinBatchTitle") }
    static var pinBatchProgress: String { s("pinBatchProgress") }
    static var pinBatchCancel: String { s("pinBatchCancel") }
    static var pinBatchCancelled: String { s("pinBatchCancelled") }
    static var pinBatchImporting: String { s("pinBatchImporting") }
    static var pinBatchImportedAll: String { s("pinBatchImportedAll") }
    static var pinBatchPartialFailure: String { s("pinBatchPartialFailure") }
    static var pinBatchPartialFailureWithNames: String { s("pinBatchPartialFailureWithNames") }
    static var pinBatchAllFailed: String { s("pinBatchAllFailed") }
    static var scrollCaptureAutoScroll: String { s("scrollCaptureAutoScroll") }
    static var scrollCaptureManualScroll: String { s("scrollCaptureManualScroll") }

    // Language
    static var languageHeader: String { s("languageHeader") }

    // Settings sidebar tabs
    static var settingsTabGeneral: String { s("settingsTabGeneral") }
    static var settingsGeneralBasic: String { s("settingsGeneralBasic") }
    static var settingsGeneralCapture: String { s("settingsGeneralCapture") }
    static var settingsGeneralRecording: String { s("settingsGeneralRecording") }
    static var settingsGeneralHistory: String { s("settingsGeneralHistory") }
    static var settingsGeneralFiles: String { s("settingsGeneralFiles") }
    static var settingsTabShortcuts: String { s("settingsTabShortcuts") }
    static var settingsTabPermissions: String { s("settingsTabPermissions") }
    static var settingsTabUpload: String { s("settingsTabUpload") }
    static var settingsTabAbout: String { s("settingsTabAbout") }
    static var settingsTabTranslation: String { s("settingsTabTranslation") }
    static var settingsTabToolbar: String { s("settingsTabToolbar") }
    static var settingsQuit: String { s("settingsQuit") }

    // Toolbar settings
    static var toolbarSettingsPrimaryTitle: String { s("toolbarSettingsPrimaryTitle") }
    static var toolbarSettingsPrimaryHint: String { s("toolbarSettingsPrimaryHint") }
    static var toolbarSettingsSideTitle: String { s("toolbarSettingsSideTitle") }
    static var toolbarSettingsSideHint: String { s("toolbarSettingsSideHint") }
    static var toolbarSettingsHiddenTitle: String { s("toolbarSettingsHiddenTitle") }
    static var toolbarSettingsHiddenHint: String { s("toolbarSettingsHiddenHint") }
    static var toolbarSettingsFootnote: String { s("toolbarSettingsFootnote") }
    static var toolbarSettingsShortcutHint: String { s("toolbarSettingsShortcutHint") }
    static func toolbarSettingsShortcutRecording(_ action: String) -> String {
        String(format: s("toolbarSettingsShortcutRecording"), action)
    }

    static var toolbarSettingsShortcutRecord: String { s("toolbarSettingsShortcutRecord") }
    static var toolbarSettingsShortcutClear: String { s("toolbarSettingsShortcutClear") }
    static var toolbarSettingsShortcutRestore: String { s("toolbarSettingsShortcutRestore") }
    static var toolbarSettingsShortcutResetAll: String { s("toolbarSettingsShortcutResetAll") }
    static var toolbarSettingsShortcutNone: String { s("toolbarSettingsShortcutNone") }
    static var toolbarSettingsShortcutUnavailable: String { s("toolbarSettingsShortcutUnavailable") }
    static var toolbarSettingsAdditionalShortcuts: String { s("toolbarSettingsAdditionalShortcuts") }
    static var toolbarSettingsReset: String { s("toolbarSettingsReset") }
    static var toolbarSettingsCancel: String { s("toolbarSettingsCancel") }
    static var toolbarSettingsApply: String { s("toolbarSettingsApply") }
    static var editorShortcutSelect: String { s("editorShortcutSelect") }
    static var editorShortcutShapeFill: String { s("editorShortcutShapeFill") }
    static func editorShortcutConflict(_ action: String) -> String {
        String(format: s("editorShortcutConflict"), action)
    }

    static var editorShortcutReserved: String { s("editorShortcutReserved") }

    // About pane
    static var aboutTagline: String { s("aboutTagline") }
    static var aboutLicense: String { s("aboutLicense") }
    static var aboutSourceCode: String { s("aboutSourceCode") }
    static var aboutStarOnGitHub: String { s("aboutStarOnGitHub") }
    static var aboutFeatureRequest: String { s("aboutFeatureRequest") }
    static var aboutBugReport: String { s("aboutBugReport") }
    static var aboutUpdateTitle: String { s("aboutUpdateTitle") }

    // Error log — About pane
    static var aboutErrorLog: String { s("aboutErrorLog") }
    static var aboutErrorLogNoCrash: String { s("aboutErrorLogNoCrash") }
    static func aboutErrorLogLastCrash(_ date: String) -> String {
        String(format: s("aboutErrorLogLastCrash"), date)
    }

    static var aboutErrorLogCopy: String { s("aboutErrorLogCopy") }
    static var aboutErrorLogCopied: String { s("aboutErrorLogCopied") }
    static var aboutErrorLogReveal: String { s("aboutErrorLogReveal") }
    static var aboutErrorLogRefresh: String { s("aboutErrorLogRefresh") }
    static var aboutErrorLogClear: String { s("aboutErrorLogClear") }
    static var aboutErrorLogEmptyBody: String { s("aboutErrorLogEmptyBody") }

    // Updates — About pane
    static var checkForUpdates: String { s("checkForUpdates") }
    static var updateChecking: String { s("updateChecking") }
    static var updateUpToDateStatus: String { s("updateUpToDateStatus") }
    static func updateNewVersionStatus(_ v: String) -> String {
        String(format: s("updateNewVersionStatus"), v)
    }

    static var updateFailedStatus: String { s("updateFailedStatus") }
    static var updateDownloadButton: String { s("updateDownloadButton") }
    static var updateRetryButton: String { s("updateRetryButton") }
    static var updateInstallNowButton: String { s("updateInstallNowButton") }
    static func updateDownloadingStatus(_ percent: Int) -> String {
        String(format: s("updateDownloadingStatus"), percent)
    }

    static var updateInstallingStatus: String { s("updateInstallingStatus") }
    static var updateInstallFailedStatus: String { s("updateInstallFailedStatus") }

    // Updates — menu bar
    static var checkForUpdatesMenu: String { s("checkForUpdatesMenu") }
    static var checkingForUpdatesMenu: String { s("checkingForUpdatesMenu") }
    static func updateAvailableMenu(_ v: String) -> String {
        String(format: s("updateAvailableMenu"), v)
    }

    static func updateDownloadingMenu(_ percent: Int) -> String {
        String(format: s("updateDownloadingMenu"), percent)
    }

    static var updateInstallingMenu: String { s("updateInstallingMenu") }
    static var updateInstallFailedMenu: String { s("updateInstallFailedMenu") }

    // Updates — progress HUD
    static var updateCheckingHUD: String { s("updateCheckingHUD") }
    static func updateDownloadingHUD(_ percent: Int) -> String {
        String(format: s("updateDownloadingHUD"), percent)
    }

    static var updateVerifyingHUD: String { s("updateVerifyingHUD") }
    static var updateUnzippingHUD: String { s("updateUnzippingHUD") }
    static var updateInstallingHUD: String { s("updateInstallingHUD") }

    // Updates — manual check result alert
    static func updateAvailableTitle(_ v: String) -> String {
        String(format: s("updateAvailableTitle"), v)
    }

    static var updateAvailableBody: String { s("updateAvailableBody") }
    static var updateUpToDateTitle: String { s("updateUpToDateTitle") }
    static func updateUpToDateBody(_ v: String) -> String {
        String(format: s("updateUpToDateBody"), v)
    }

    static var updateFailedTitle: String { s("updateFailedTitle") }
    static var updateFailedBody: String { s("updateFailedBody") }
    static var updateInstallFailedTitle: String { s("updateInstallFailedTitle") }
    static var updateInstallFailedBody: String { s("updateInstallFailedBody") }
    static var updateOpenPageButton: String { s("updateOpenPageButton") }
    static var updateSkipButton: String { s("updateSkipButton") }
    static var updateLaterButton: String { s("updateLaterButton") }
    static var updateOKButton: String { s("updateOKButton") }

    // Quit confirmation dialog
    static var quitConfirmTitle: String { s("quitConfirmTitle") }
    static var quitConfirmMessage: String { s("quitConfirmMessage") }
    static var quitConfirmAction: String { s("quitConfirmAction") }
    static var quitConfirmCancel: String { s("quitConfirmCancel") }

    // Upload — toolbar / toast / progress
    static var tipUpload: String { s("tipUpload") }
    static var uploadingTitle: String { s("uploadingTitle") }
    static var uploadCopied: String { s("uploadCopied") }
    static var uploadCopiedMarkdown: String { s("uploadCopiedMarkdown") }
    static var uploadNoProvider: String { s("uploadNoProvider") }
    static var uploadFailedPrefix: String { s("uploadFailedPrefix") }

    // Upload — settings tab
    static var uploadDefaultProvider: String { s("uploadDefaultProvider") }
    static var uploadDefaultNone: String { s("uploadDefaultNone") }
    static var uploadSetDefaultButton: String { s("uploadSetDefaultButton") }
    static var uploadSaveButton: String { s("uploadSaveButton") }
    static var uploadClearButton: String { s("uploadClearButton") }
    static var uploadSavedToast: String { s("uploadSavedToast") }
    static var uploadCurrentDefault: String { s("uploadCurrentDefault") }
    static var uploadMarkdownToggleTitle: String { s("uploadMarkdownToggleTitle") }
    static var uploadMarkdownToggleSubtitle: String { s("uploadMarkdownToggleSubtitle") }
    static var filenameRuleTitle: String { s("filenameRuleTitle") }
    static var filenameRuleSubtitle: String { s("filenameRuleSubtitle") }
    static var filenameRulePresetLabel: String { s("filenameRulePresetLabel") }
    static var filenameRulePresetCustom: String { s("filenameRulePresetCustom") }
    static var filenameRulePresetShort: String { s("filenameRulePresetShort") }
    static var filenameRulePresetCompact: String { s("filenameRulePresetCompact") }
    static var filenameRulePresetUnique: String { s("filenameRulePresetUnique") }
    static var filenameRulePresetCounter: String { s("filenameRulePresetCounter") }
    static var filenameRulePresetRestore: String { s("filenameRulePresetRestore") }
    static var filenameRuleImageLabel: String { s("filenameRuleImageLabel") }
    static var filenameRuleRecordingLabel: String { s("filenameRuleRecordingLabel") }
    static var filenameRuleVariablesLabel: String { s("filenameRuleVariablesLabel") }
    static var filenameRuleVariableDate: String { s("filenameRuleVariableDate") }
    static var filenameRuleVariableTime: String { s("filenameRuleVariableTime") }
    static var filenameRuleVariableDaily: String { s("filenameRuleVariableDaily") }
    static var filenameRuleVariableRandom: String { s("filenameRuleVariableRandom") }
    static var filenameRuleVariableSize: String { s("filenameRuleVariableSize") }
    static func filenameRulePreview(_ value: String) -> String {
        String(format: s("filenameRulePreview"), value)
    }

    // Upload — provider field labels
    static var uploadFieldBucket: String { s("uploadFieldBucket") }
    static var uploadFieldBucketSpace: String { s("uploadFieldBucketSpace") }
    static var uploadFieldRegion: String { s("uploadFieldRegion") }
    static var uploadFieldRegionOptional: String { s("uploadFieldRegionOptional") }
    static var uploadFieldPathOptional: String { s("uploadFieldPathOptional") }
    static var uploadFieldCustomUrlOptional: String { s("uploadFieldCustomUrlOptional") }
    static var uploadFieldPublicDomain: String { s("uploadFieldPublicDomain") }
    static var uploadFieldEndpointArea: String { s("uploadFieldEndpointArea") }
    static var uploadFieldEndpointOptional: String { s("uploadFieldEndpointOptional") }
    static var uploadFieldAccountId: String { s("uploadFieldAccountId") }
    static var uploadTestImageFailed: String { s("uploadTestImageFailed") }

    // Upload — file dialog
    static var finderUploadDialogTitle: String { s("finderUploadDialogTitle") }
    static var finderUploadDialogHeading: String { s("finderUploadDialogHeading") }
    static func finderUploadSummary(_ count: Int, _ provider: String) -> String {
        String(format: s("finderUploadSummary"), count, provider)
    }

    static var finderUploadSelectAll: String { s("finderUploadSelectAll") }
    static func finderUploadAction(_ count: Int) -> String {
        String(format: s("finderUploadAction"), count)
    }

    static func finderUploadRetryAction(_ count: Int) -> String {
        String(format: s("finderUploadRetryAction"), count)
    }

    static func finderUploadingProgress(_ current: Int, _ total: Int) -> String {
        String(format: s("finderUploadingProgress"), current, total)
    }

    static var finderUploadSucceeded: String { s("finderUploadSucceeded") }
    static var finderUploadFailed: String { s("finderUploadFailed") }
    static var finderUploadErrorLogTitle: String { s("finderUploadErrorLogTitle") }
    static var finderUploadUnknownSize: String { s("finderUploadUnknownSize") }
    static func finderUploadReadFailed(_ message: String) -> String {
        String(format: s("finderUploadReadFailed"), message)
    }

    static func finderUploadCompleted(_ count: Int) -> String {
        String(format: s("finderUploadCompleted"), count)
    }

    // Upload — provider names
    static var providerTencentCOS: String { s("providerTencentCOS") }
    static var providerQiniuKodo: String { s("providerQiniuKodo") }
    static var providerAliyunOSS: String { s("providerAliyunOSS") }

    // Upload — errors
    static var uploadErrMissingConfig: String { s("uploadErrMissingConfig") }
    static var uploadErrInvalidConfigPrefix: String { s("uploadErrInvalidConfigPrefix") }
    static var uploadErrNetworkPrefix: String { s("uploadErrNetworkPrefix") }
    static func uploadErrServerPrefix(_ code: Int) -> String {
        String(format: s("uploadErrServerPrefix"), code)
    }

    static var uploadErrUnexpectedResponsePrefix: String { s("uploadErrUnexpectedResponsePrefix") }
    static func missingField(_ key: String) -> String {
        String(format: s("missingField"), key)
    }

    // Upload — test/validation pill
    static var uploadStatusUntested: String { s("uploadStatusUntested") }
    static var uploadStatusTesting: String { s("uploadStatusTesting") }
    static var uploadStatusValid: String { s("uploadStatusValid") }
    static var uploadStatusInvalid: String { s("uploadStatusInvalid") }

    // Upload — log lines
    static var uploadLogStartingTest: String { s("uploadLogStartingTest") }
    static var uploadLogConfigSaved: String { s("uploadLogConfigSaved") }
    static func uploadLogMissingFields(_ keys: [String]) -> String {
        String(format: s("uploadLogMissingFields"), keys.joined(separator: ", "))
    }

    static func uploadLogTestSucceeded(_ url: String) -> String {
        String(format: s("uploadLogTestSucceeded"), url)
    }

    static func uploadLogTestFailed(_ message: String) -> String {
        String(format: s("uploadLogTestFailed"), message)
    }

    static var uploadLogProviderDisabled: String { s("uploadLogProviderDisabled") }
    static var uploadLogConfigCleared: String { s("uploadLogConfigCleared") }

    // Permissions — status label
    static var permissionGranted: String { s("permissionGranted") }
    static var permissionNotGranted: String { s("permissionNotGranted") }

    // OCR & Translation — result panel
    static var ocrTextHeader: String { s("ocrTextHeader") }
    static var settingsTabOCR: String { s("settingsTabOCR") }
    static var ocrProviderApple: String { s("ocrProviderApple") }
    static var ocrProviderBaidu: String { s("ocrProviderBaidu") }
    static var ocrProviderTencent: String { s("ocrProviderTencent") }
    static var ocrProviderCompatible: String { s("ocrProviderCompatible") }
    static var ocrProviderLabel: String { s("ocrProviderLabel") }
    static var ocrEndpointLabel: String { s("ocrEndpointLabel") }
    static var ocrModelLabel: String { s("ocrModelLabel") }
    static var ocrRegionLabel: String { s("ocrRegionLabel") }
    static var ocrOptionalKey: String { s("ocrOptionalKey") }
    static var ocrVisionModelHint: String { s("ocrVisionModelHint") }
    static var ocrLocalDescription: String { s("ocrLocalDescription") }
    static var ocrCloudDescription: String { s("ocrCloudDescription") }
    static var ocrCompatibleDescription: String { s("ocrCompatibleDescription") }
    static var ocrOllamaDescription: String { s("ocrOllamaDescription") }
    static var ocrTextOnlyDescription: String { s("ocrTextOnlyDescription") }
    static var ocrDocumentation: String { s("ocrDocumentation") }
    static var ocrSettingsSaved: String { s("ocrSettingsSaved") }
    static var ocrConfigurationError: String { s("ocrConfigurationError") }
    static var ocrEndpointError: String { s("ocrEndpointError") }
    static var ocrImageError: String { s("ocrImageError") }
    static var ocrResponseError: String { s("ocrResponseError") }
    static var ocrTimeoutError: String { s("ocrTimeoutError") }
    static var ocrRequestFailed: String { s("ocrRequestFailed") }
    static var ocrRecognizing: String { s("ocrRecognizing") }
    static var ocrNoText: String { s("ocrNoText") }
    static var ocrCopy: String { s("ocrCopy") }
    static var ocrCopied: String { s("ocrCopied") }
    static var ocrRetry: String { s("ocrRetry") }
    static var ocrTranslating: String { s("ocrTranslating") }
    static var ocrTranslateFailedPrefix: String { s("ocrTranslateFailedPrefix") }
    static var ocrNoProviderTitle: String { s("ocrNoProviderTitle") }
    static var ocrNoProviderHint: String { s("ocrNoProviderHint") }
    static var ocrOpenSettings: String { s("ocrOpenSettings") }
    static var ocrLineCopied: String { s("ocrLineCopied") }
    static var copyImageTextCopying: String { s("copyImageTextCopying") }
    static var copyImageTextCopied: String { s("copyImageTextCopied") }
    static var copyImageTextNoText: String { s("copyImageTextNoText") }
    static var screenshotTranslationHeader: String { s("screenshotTranslationHeader") }
    static func screenshotTranslationLanguageButton(_ language: String) -> String {
        String(format: s("screenshotTranslationLanguageButton"), language)
    }

    static var dictionaryEntryLabel: String { s("dictionaryEntryLabel") }
    static var dictionaryPhoneticLabel: String { s("dictionaryPhoneticLabel") }
    static var dictionaryPartOfSpeechLabel: String { s("dictionaryPartOfSpeechLabel") }
    static var dictionaryDefinitionLabel: String { s("dictionaryDefinitionLabel") }
    static var dictionaryExampleLabel: String { s("dictionaryExampleLabel") }
    static var dictionaryDifficultyLabel: String { s("dictionaryDifficultyLabel") }
    static var dictionaryNoProviderTitle: String { s("dictionaryNoProviderTitle") }
    static var dictionaryNoProviderHint: String { s("dictionaryNoProviderHint") }

    // Translation — settings tab
    static var translationDictionaryModeTitle: String { s("translationDictionaryModeTitle") }
    static var translationDictionaryModeSubtitle: String { s("translationDictionaryModeSubtitle") }
    static var translationTargetLanguage: String { s("translationTargetLanguage") }
    static var translationTargetHint: String { s("translationTargetHint") }
    static var translationApiKey: String { s("translationApiKey") }
    static var translationApiKeyOptional: String { s("translationApiKeyOptional") }
    static var translationModel: String { s("translationModel") }
    static var translationEndpoint: String { s("translationEndpoint") }
    static var translationEndpointOptional: String { s("translationEndpointOptional") }
    static var translationSave: String { s("translationSave") }
    static var translationClear: String { s("translationClear") }
    static var translationConfigSaved: String { s("translationConfigSaved") }
    static var translationTesting: String { s("translationTesting") }
    static var translationTestPassed: String { s("translationTestPassed") }
    static var translationTestFailed: String { s("translationTestFailed") }
    static var translationTestFailedTitle: String { s("translationTestFailedTitle") }
    static var translationProviderCustom: String { s("translationProviderCustom") }
    static var translationAppleSubtitle: String { s("translationAppleSubtitle") }
    static var translationErrAppleUnavailable: String { s("translationErrAppleUnavailable") }
    static var translationMoveUp: String { s("translationMoveUp") }
    static var translationMoveDown: String { s("translationMoveDown") }

    // Translation — target language names
    static var transLangChinese: String { s("transLangChinese") }
    static var transLangEnglish: String { s("transLangEnglish") }
    static var transLangJapanese: String { s("transLangJapanese") }
    static var transLangKorean: String { s("transLangKorean") }

    // Translation — errors
    static var translationErrMissingAPIKey: String { s("translationErrMissingAPIKey") }
    static var translationErrBadEndpoint: String { s("translationErrBadEndpoint") }
    static var translationErrBadResponse: String { s("translationErrBadResponse") }

    // Image Merge workbench
    static var imageMergeWindowTitle: String { s("imageMergeWindowTitle") }
    static var imageMergeSources: String { s("imageMergeSources") }
    static var imageMergeAddFiles: String { s("imageMergeAddFiles") }
    static var imageMergeAddFromClipboard: String { s("imageMergeAddFromClipboard") }
    static var imageMergeImageList: String { s("imageMergeImageList") }
    static var imageMergeTemplate: String { s("imageMergeTemplate") }
    static var imageMergeTemplateHorizontal: String { s("imageMergeTemplateHorizontal") }
    static var imageMergeTemplateVertical: String { s("imageMergeTemplateVertical") }
    static var imageMergeTemplateGrid: String { s("imageMergeTemplateGrid") }
    static var imageMergeTemplateLongStitch: String { s("imageMergeTemplateLongStitch") }
    static var imageMergeLayout: String { s("imageMergeLayout") }
    static var imageMergeSpacing: String { s("imageMergeSpacing") }
    static var imageMergeMargin: String { s("imageMergeMargin") }
    static var imageMergeCornerRadius: String { s("imageMergeCornerRadius") }
    static var imageMergeBackground: String { s("imageMergeBackground") }
    static var imageMergeTransparent: String { s("imageMergeTransparent") }
    static var imageMergeSolid: String { s("imageMergeSolid") }
    static var imageMergeOutput: String { s("imageMergeOutput") }
    static var imageMergeCopy: String { s("imageMergeCopy") }
    static var imageMergeSave: String { s("imageMergeSave") }
    static var imageMergeContinueEditing: String { s("imageMergeContinueEditing") }
    static var imageMergeClose: String { s("imageMergeClose") }
    static var imageMergeEmptyTitle: String { s("imageMergeEmptyTitle") }
    static var imageMergeEmptyBody: String { s("imageMergeEmptyBody") }
    static var imageMergeClipboardSourceName: String { s("imageMergeClipboardSourceName") }
}

#endif
