import Foundation
import NativeFeatureContracts
import SQLite3

/// Private per-plugin data root supplied by the host. Legacy files are copied,
/// never moved/deleted, and SQLite is snapshotted through its backup API.
enum NativeFeatureStorage {
    static func directory(for kind: NativeFeatureKind) -> URL {
        if let path = ProcessInfo.processInfo.environment["MACTOOL_PLUGIN_DATA_ROOT"] {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return URL.applicationSupportDirectory.appendingPathComponent("MacTool-plugins", isDirectory: true)
            .appendingPathComponent("com.mactool.feature." + kind.rawValue, isDirectory: true)
    }

    static func migrateLegacyData(for kind: NativeFeatureKind) async throws {
        try await Task.detached { try migrate(kind) }.value
    }

    private static func migrate(_ kind: NativeFeatureKind) throws {
        try migrate(kind, root: directory(for: kind),
                    legacy: URL.applicationSupportDirectory.appendingPathComponent("MacTool", isDirectory: true),
                    defaults: .standard,
                    legacyValues: UserDefaults.standard.persistentDomain(forName: "com.mactool.MacTool") ?? [:],
                    allowImport: ProcessInfo.processInfo.environment["MACTOOL_PLUGIN_ALLOW_LEGACY_IMPORT"] != "0")
    }

    static func migrate(_ kind: NativeFeatureKind, root: URL, legacy: URL,
                        defaults: UserDefaults, legacyValues: [String: Any], allowImport: Bool) throws {
        let marker = "mactool.plugin.legacy-import-v1"
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        guard !defaults.bool(forKey: marker) else { return }
        guard allowImport else { defaults.set(true, forKey: marker); return }
        let name: String?
        switch kind {
        case .clipboard: name = "ClipboardLibrary.sqlite"
        case .launcher: name = "apps.json"
        case .screenshot: name = "upload-history.json"
        case .scroll: name = nil
        }
        if let name {
            let source = legacy.appendingPathComponent(name)
            let destination = root.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: source.path), !FileManager.default.fileExists(atPath: destination.path) {
                if kind == .clipboard { try snapshotSQLite(source: source, destination: destination) }
                else { try FileManager.default.copyItem(at: source, to: destination) }
            }
        }
        let allowed = preferenceKeys(kind)
        for (key, value) in legacyValues where allowed.contains(key) || key == "appLanguage" || ownsPreference(key, kind: kind) || key.hasPrefix(hotkeyPrefix(kind)) || key.hasPrefix(hotkeyPrefix(kind).replacingOccurrences(of: "mactool.hotkey.", with: "KeyboardShortcuts_")) {
            if defaults.object(forKey: key) == nil { defaults.set(value, forKey: key) }
        }
        defaults.set(true, forKey: marker)
    }

    private static func snapshotSQLite(source: URL, destination: URL) throws {
        var sourceDB: OpaquePointer?
        var destinationDB: OpaquePointer?
        var complete = false
        defer {
            if let sourceDB { sqlite3_close(sourceDB) }
            if let destinationDB { sqlite3_close(destinationDB) }
            if !complete { try? FileManager.default.removeItem(at: destination) }
        }
        guard sqlite3_open_v2(source.path, &sourceDB, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              sqlite3_open_v2(destination.path, &destinationDB, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK,
              let backup = sqlite3_backup_init(destinationDB, "main", sourceDB, "main") else {
            throw CocoaError(.fileReadUnknown)
        }
        let result = sqlite3_backup_step(backup, -1)
        let finished = sqlite3_backup_finish(backup)
        guard result == SQLITE_DONE, finished == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        complete = true
    }

    private static func hotkeyPrefix(_ kind: NativeFeatureKind) -> String {
        switch kind {
        case .clipboard: return "mactool.hotkey.popup"
        case .screenshot: return "mactool.hotkey.screenshot."
        case .launcher: return "mactool.hotkey.launcher."
        case .scroll: return "mactool.input."
        }
    }

    private static func preferenceKeys(_ kind: NativeFeatureKind) -> Set<String> {
        switch kind {
        case .clipboard: return ["ignoreEvents", "ignoreOnlyNextEvent", "ignoreAllAppsExceptListed",
            "pasteByDefault", "clipboardCheckInterval", "historySize", "clearOnQuit", "clearSystemClipboard",
            "popupPosition", "ignoredApps", "ignoredPasteboardTypes", "ignoreRegexp", "enabledPasteboardTypes"]
        case .launcher: return ["EnableShortcut", "EnableDeactivateKey", "DeactivateKey", "DelayInterval"]
        case .scroll, .screenshot: return []
        }
    }

    private static func ownsPreference(_ key: String, kind: NativeFeatureKind) -> Bool {
        let prefixes: [String]
        switch kind {
        case .clipboard: prefixes = ["mactool.clipboard."]
        case .screenshot: prefixes = ["mactool.screenshot.", "screenshot.", "editor.", "ocr.", "translation.", "uploader."]
        case .launcher: prefixes = ["mactool.launcher."]
        case .scroll: prefixes = ["mactool.input."]
        }
        return prefixes.contains { key.hasPrefix($0) }
    }
}
