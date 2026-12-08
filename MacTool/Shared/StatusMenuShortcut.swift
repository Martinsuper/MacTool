import AppKit
import Carbon

extension Hotkey {
    var menuKeyEquivalent: String? {
        let special: [UInt32: UInt16] = [
            36: 0x0D, 48: 0x09, 49: 0x20, 51: 0x08, 53: 0x1B,
            96: UInt16(NSF5FunctionKey), 97: UInt16(NSF6FunctionKey), 98: UInt16(NSF7FunctionKey),
            99: UInt16(NSF3FunctionKey), 100: UInt16(NSF8FunctionKey), 101: UInt16(NSF9FunctionKey),
            103: UInt16(NSF11FunctionKey), 109: UInt16(NSF10FunctionKey), 111: UInt16(NSF12FunctionKey),
            115: UInt16(NSHomeFunctionKey), 116: UInt16(NSPageUpFunctionKey), 117: UInt16(NSDeleteFunctionKey),
            118: UInt16(NSF4FunctionKey), 119: UInt16(NSEndFunctionKey), 120: UInt16(NSF2FunctionKey),
            121: UInt16(NSPageDownFunctionKey), 122: UInt16(NSF1FunctionKey),
            123: UInt16(NSLeftArrowFunctionKey), 124: UInt16(NSRightArrowFunctionKey),
            125: UInt16(NSDownArrowFunctionKey), 126: UInt16(NSUpArrowFunctionKey)
        ]
        if let value = special[key], let scalar = UnicodeScalar(value) { return String(scalar) }
        return keyLabel.count == 1 ? keyLabel.lowercased() : nil
    }

    var menuModifierFlags: NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if modifiers & UInt32(cmdKey) != 0 { flags.insert(.command) }
        if modifiers & UInt32(optionKey) != 0 { flags.insert(.option) }
        if modifiers & UInt32(shiftKey) != 0 { flags.insert(.shift) }
        if modifiers & UInt32(controlKey) != 0 { flags.insert(.control) }
        return flags
    }
}

extension NSMenuItem {
    /// Menu items are rebuilt on open, so edited and removed shortcuts stay in sync.
    @MainActor
    func showShortcut(for name: GlobalHotkeys.Name) {
        guard let shortcut = GlobalHotkeys.shared.shortcut(for: name), let key = shortcut.menuKeyEquivalent else {
            keyEquivalent = ""
            keyEquivalentModifierMask = []
            return
        }
        keyEquivalent = key
        keyEquivalentModifierMask = shortcut.menuModifierFlags
    }
}
