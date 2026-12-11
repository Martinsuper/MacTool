import AppKit
import Carbon
import SwiftUI

struct Hotkey: Codable, Equatable {
    let key: UInt32
    let modifiers: UInt32

    init(key: UInt32, modifiers: NSEvent.ModifierFlags) {
        self.key = key
        var flags: UInt32 = 0
        if modifiers.contains(.command) { flags |= UInt32(cmdKey) }
        if modifiers.contains(.option) { flags |= UInt32(optionKey) }
        if modifiers.contains(.shift) { flags |= UInt32(shiftKey) }
        if modifiers.contains(.control) { flags |= UInt32(controlKey) }
        self.modifiers = flags
    }

    private init(key: UInt32, carbonModifiers: UInt32) {
        self.key = key
        self.modifiers = carbonModifiers
    }

    static func imported(key: UInt32, modifiers: UInt32) -> Self {
        Self(key: key, carbonModifiers: modifiers)
    }

    var label: String {
        let flags: [(Int, String)] = [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")]
        let symbols = flags.compactMap { modifiers & UInt32($0.0) != 0 ? $0.1 : nil }.joined()
        return symbols + keyLabel
    }

    var keyLabel: String {
        let labels: [UInt32: String] = [
            0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X", 8: "C", 9: "V", 11: "B",
            12: "Q", 13: "W", 14: "E", 15: "R", 16: "Y", 17: "T", 18: "1", 19: "2", 20: "3", 21: "4",
            22: "6", 23: "5", 24: "=", 25: "9", 26: "7", 27: "-", 28: "8", 29: "0", 30: "]", 31: "O",
            32: "U", 33: "[", 34: "I", 35: "P", 36: "↩", 37: "L", 38: "J", 39: "'", 40: "K", 41: ";",
            42: "\\", 43: ",", 44: "/", 45: "N", 46: "M", 47: ".", 48: "⇥", 49: "空格", 50: "`", 51: "⌫",
            53: "Esc", 96: "F5", 97: "F6", 98: "F7", 99: "F3", 100: "F8", 101: "F9", 103: "F11", 109: "F10",
            111: "F12", 115: "↖", 116: "⇞", 117: "⌦", 118: "F4", 119: "↘", 120: "F2", 121: "⇟",
            122: "F1", 123: "←", 124: "→", 125: "↓", 126: "↑"
        ]
        return labels[key] ?? "键码 \(key)"
    }

    var isSuitable: Bool {
        key <= 127 && (modifiers != 0 || [96, 97, 98, 99, 100, 101, 103, 109, 111, 118, 120, 122].contains(key))
    }
}

@MainActor
final class GlobalHotkeys {
    struct Name {
        let rawValue: String
        let initial: Hotkey?
        init(_ rawValue: String, initial: Hotkey? = nil) {
            self.rawValue = rawValue
            self.initial = initial
        }
    }

    static let shared = GlobalHotkeys()
    private static let signature: OSType = 0x4d544855

    private struct Registered {
        let id: UInt32
        let ref: EventHotKeyRef
    }

    private var enabled: [String: Name] = [:]
    private var handlers: [String: () -> Void] = [:]
    private var registered: [String: Registered] = [:]
    private var eventHandler: EventHandlerRef?
    private var nextID: UInt32 = 1
    private var recorder: Any?
    private var completion: ((Hotkey?) -> Void)?
    private var focusObserver: NSObjectProtocol?

    private init() {}

    func shortcut(for name: Name) -> Hotkey? {
        let preferences = UserDefaults.standard
        let key = preferenceKey(name)
        if let value = preferences.object(forKey: key) {
            if let data = value as? Data { return try? JSONDecoder().decode(Hotkey.self, from: data) }
            return nil
        }

        // Read the serialized shortcut format shipped in earlier MacTool releases.
        let previous = preferences.object(forKey: "KeyboardShortcuts_\(name.rawValue)")
        if let disabled = previous as? Bool, !disabled { return nil }
        if let serialized = previous as? String,
           let data = serialized.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: UInt32],
           let code = object["carbonKeyCode"], let flags = object["carbonModifiers"] {
            return Hotkey.imported(key: code, modifiers: flags)
        }
        return name.initial
    }

    func onKeyDown(for name: Name, _ handler: @escaping () -> Void) {
        handlers[name.rawValue] = handler
    }

    func enable(_ name: Name) {
        enabled[name.rawValue] = name
        if completion == nil { _ = register(name) }
    }

    func disable(_ name: Name) {
        enabled.removeValue(forKey: name.rawValue)
        unregister(name)
    }

    @discardableResult
    func setShortcut(_ value: Hotkey?, for name: Name) -> Bool {
        if let value {
            guard value.isSuitable,
                  !enabled.values.contains(where: { $0.rawValue != name.rawValue && shortcut(for: $0) == value }) else { return false }
        }
        let preferences = UserDefaults.standard
        let key = preferenceKey(name)
        let oldValue = preferences.object(forKey: key)
        unregister(name)
        if let value, let data = try? JSONEncoder().encode(value) {
            preferences.set(data, forKey: key)
        } else {
            preferences.set(false, forKey: key)
        }
        if enabled[name.rawValue] != nil, completion == nil, !register(name) {
            preferences.set(oldValue, forKey: key)
            _ = register(name)
            return false
        }
        return true
    }

    func beginRecording(_ reply: @escaping (Hotkey?) -> Void) {
        endRecording(nil)
        completion = reply
        for name in enabled.values { unregister(name) }
        recorder = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            if event.keyCode == 53 && event.modifierFlags.isDisjoint(with: [.command, .option, .shift, .control]) {
                self.endRecording(nil)
            } else {
                let shortcut = Hotkey(key: UInt32(event.keyCode), modifiers: event.modifierFlags)
                if shortcut.isSuitable { self.endRecording(shortcut) } else { NSSound.beep() }
            }
            return nil
        }
        focusObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.endRecording(nil) } }
    }

    func cancelRecording() { endRecording(nil) }

    private func endRecording(_ shortcut: Hotkey?) {
        guard let reply = completion else { return }
        if let recorder { NSEvent.removeMonitor(recorder) }
        if let focusObserver { NotificationCenter.default.removeObserver(focusObserver) }
        recorder = nil
        focusObserver = nil
        completion = nil
        for name in enabled.values { _ = register(name) }
        reply(shortcut)
    }

    private func preferenceKey(_ name: Name) -> String { "mactool.hotkey.\(name.rawValue)" }

    private func register(_ name: Name) -> Bool {
        if registered[name.rawValue] != nil { return true }
        guard let value = shortcut(for: name) else { return true }
        guard AppRuntime.shouldRunAppStartupSideEffects else { return true }
        guard installHandler() else { return false }
        var ref: EventHotKeyRef?
        let id = nextID
        nextID &+= 1
        let status = RegisterEventHotKey(value.key, value.modifiers,
                                         EventHotKeyID(signature: Self.signature, id: id),
                                         GetApplicationEventTarget(), 0, &ref)
        guard status == noErr, let ref else { return false }
        registered[name.rawValue] = Registered(id: id, ref: ref)
        return true
    }

    private func unregister(_ name: Name) {
        if let existing = registered.removeValue(forKey: name.rawValue) {
            UnregisterEventHotKey(existing.ref)
        }
    }

    private func installHandler() -> Bool {
        if eventHandler != nil { return true }
        var kind = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let userData = Unmanaged.passUnretained(self).toOpaque()
        let callback: EventHandlerUPP = { _, event, pointer in
            guard let event, let pointer else { return OSStatus(eventNotHandledErr) }
            var hotkey = EventHotKeyID()
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                           EventParamType(typeEventHotKeyID), nil,
                                           MemoryLayout<EventHotKeyID>.size, nil, &hotkey)
            guard status == noErr else { return status }
            return MainActor.assumeIsolated {
                let owner = Unmanaged<GlobalHotkeys>.fromOpaque(pointer).takeUnretainedValue()
                guard hotkey.signature == GlobalHotkeys.signature,
                      let name = owner.registered.first(where: { $0.value.id == hotkey.id })?.key,
                      let action = owner.handlers[name] else { return OSStatus(eventNotHandledErr) }
                action()
                return noErr
            }
        }
        return InstallEventHandler(GetApplicationEventTarget(), callback, 1, &kind, userData, &eventHandler) == noErr
    }
}

struct HotkeyRecorder: View {
    let name: GlobalHotkeys.Name
    @State private var shortcut: Hotkey?
    @State private var listening = false
    @State private var conflict = false

    var body: some View {
        HStack(spacing: 5) {
            Button(listening ? "按下快捷键…" : shortcut?.label ?? "录制快捷键") {
                if listening {
                    GlobalHotkeys.shared.cancelRecording()
                } else {
                    listening = true
                    GlobalHotkeys.shared.beginRecording { value in
                        listening = false
                        guard let value else { return }
                        if GlobalHotkeys.shared.setShortcut(value, for: name) { shortcut = value }
                        else { conflict = true }
                    }
                }
            }
            if shortcut != nil {
                Button { GlobalHotkeys.shared.setShortcut(nil, for: name); shortcut = nil } label: {
                    Image(systemName: "xmark.circle")
                }
                .buttonStyle(.plain).help("清除快捷键")
            }
        }
        .onAppear { shortcut = GlobalHotkeys.shared.shortcut(for: name) }
        .onDisappear { if listening { GlobalHotkeys.shared.cancelRecording() } }
        .alert("该快捷键已被使用", isPresented: $conflict) {
            Button("确定", role: .cancel) {}
        }
    }
}
