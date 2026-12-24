import AppKit
import Carbon.HIToolbox
import GalaxyCore

/// A shortcut that works whatever app is in front. Carbon's hot keys, unlike a
/// key monitor, need no Input Monitoring or Accessibility permission, and the app
/// in front never sees the key.
@MainActor
final class GlobalHotKey {
    var onPress: (() -> Void)?
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?

    /// Replaces the shortcut (nil: none). False if macOS refuses it.
    @discardableResult
    func set(_ shortcut: MultiControlShortcut?) -> Bool {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = nil
        guard let shortcut else { return true }
        installHandler()
        let id = EventHotKeyID(signature: 0x4743_4D43 /* GCMC */, id: 1)
        let status = RegisterEventHotKey(UInt32(shortcut.keyCode), shortcut.carbonModifiers, id, GetApplicationEventTarget(), 0, &hotKey)
        if status != noErr { Log.link.error("Multi Control: shortcut not registered (\(status, privacy: .public))") }
        return status == noErr
    }

    private func installHandler() {
        guard handler == nil else { return }
        var pressed = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, refcon in
            guard let refcon else { return OSStatus(eventNotHandledErr) }
            let this = Unmanaged<GlobalHotKey>.fromOpaque(refcon).takeUnretainedValue()
            MainActor.assumeIsolated { this.onPress?() }
            return noErr
        }, 1, &pressed, Unmanaged.passUnretained(self).toOpaque(), &handler)
    }
}

extension MultiControlShortcut {
    var carbonModifiers: UInt32 {
        [(Self.command, cmdKey), (Self.option, optionKey), (Self.control, controlKey), (Self.shift, shiftKey)]
            .reduce(0) { modifiers & $1.0 != 0 ? $0 | UInt32($1.1) : $0 }
    }

    /// Whether macOS itself uses it (System Settings > Keyboard > Keyboard Shortcuts).
    var usedByMacOS: Bool {
        var list: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&list) == noErr, let keys = list?.takeRetainedValue() as? [[String: Any]] else { return false }
        let mask = UInt32(cmdKey | optionKey | controlKey | shiftKey)
        return keys.contains { key in
            key[kHISymbolicHotKeyEnabled] as? Bool == true
                && key[kHISymbolicHotKeyCode] as? Int == Int(keyCode)
                && (key[kHISymbolicHotKeyModifiers] as? Int).map { UInt32(truncatingIfNeeded: $0) & mask } == carbonModifiers
        }
    }

    /// As menus write it, with the key's name on the current keyboard layout: "⌃⌥⌘M".
    @MainActor var label: String {
        [(Self.control, "⌃"), (Self.option, "⌥"), (Self.shift, "⇧"), (Self.command, "⌘")]
            .reduce("") { modifiers & $1.0 != 0 ? $0 + $1.1 : $0 } + keyName
    }

    private static let keyNames: [Int: String] = [
        kVK_Return: "↩", kVK_Tab: "⇥", kVK_Space: "␣", kVK_Delete: "⌫", kVK_Escape: "⎋", kVK_ForwardDelete: "⌦",
        kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
        kVK_Home: "↖", kVK_End: "↘", kVK_PageUp: "⇞", kVK_PageDown: "⇟", kVK_ANSI_KeypadEnter: "⌤",
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6", kVK_F7: "F7",
        kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12", kVK_F13: "F13",
        kVK_F14: "F14", kVK_F15: "F15", kVK_F16: "F16", kVK_F17: "F17", kVK_F18: "F18", kVK_F19: "F19", kVK_F20: "F20",
    ]

    @MainActor private var keyName: String {
        if let name = Self.keyNames[Int(keyCode)] { return name }
        let unknown = "#\(keyCode)"
        guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return unknown }
        let layout = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue() as Data
        var dead: UInt32 = 0, length = 0
        var characters = [UniChar](repeating: 0, count: 4)
        let status = layout.withUnsafeBytes { bytes in
            UCKeyTranslate(bytes.bindMemory(to: UCKeyboardLayout.self).baseAddress, keyCode, UInt16(kUCKeyActionDisplay), 0,
                           UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysMask), &dead, characters.count, &length, &characters)
        }
        let name = String(utf16CodeUnits: characters, count: length).trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
        return status == noErr && !name.isEmpty ? name.uppercased() : unknown
    }
}
