import Carbon.HIToolbox
import AppKit

/// A global shortcut choice. Presets instead of a free-form recorder: every
/// option is known to register cleanly and not collide with system shortcuts.
struct HotKeyPreset: Identifiable, Equatable {
    let id: String
    let title: String
    let keyCode: Int
    let carbonModifiers: Int
    let menuKey: String
    let menuModifiers: NSEvent.ModifierFlags

    static let all: [HotKeyPreset] = [
        .init(id: "cmd1", title: "⌘1", keyCode: kVK_ANSI_1, carbonModifiers: cmdKey,
              menuKey: "1", menuModifiers: [.command]),
        .init(id: "cmdShiftV", title: "⇧⌘V", keyCode: kVK_ANSI_V, carbonModifiers: cmdKey | shiftKey,
              menuKey: "v", menuModifiers: [.command, .shift]),
        .init(id: "optV", title: "⌥V", keyCode: kVK_ANSI_V, carbonModifiers: optionKey,
              menuKey: "v", menuModifiers: [.option]),
        .init(id: "ctrlCmdV", title: "⌃⌘V", keyCode: kVK_ANSI_V, carbonModifiers: controlKey | cmdKey,
              menuKey: "v", menuModifiers: [.control, .command]),
        .init(id: "optSpace", title: "⌥Space", keyCode: kVK_Space, carbonModifiers: optionKey,
              menuKey: " ", menuModifiers: [.option]),
    ]

    static var saved: HotKeyPreset {
        let id = UserDefaults.standard.string(forKey: "hotKeyPreset")
        return all.first { $0.id == id } ?? all[0]
    }
}

/// Global hotkey via Carbon — works without accessibility permission.
@MainActor
final class HotKeyCenter {
    static let shared = HotKeyCenter()
    private var hotKeyRef: EventHotKeyRef?
    private var handlerInstalled = false
    private var handler: (() -> Void)?

    /// Registers (or re-registers) the global shortcut. Returns false if the
    /// system refused it (e.g. another app already owns the combination).
    @discardableResult
    func register(_ preset: HotKeyPreset, handler: @escaping () -> Void) -> Bool {
        self.handler = handler
        if !handlerInstalled {
            handlerInstalled = true
            var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            let selfPtr = Unmanaged.passUnretained(self).toOpaque()
            InstallEventHandler(GetApplicationEventTarget(), { _, _, userData in
                guard let userData else { return noErr }
                let center = Unmanaged<HotKeyCenter>.fromOpaque(userData).takeUnretainedValue()
                DispatchQueue.main.async { MainActor.assumeIsolated { center.handler?() } }
                return noErr
            }, 1, &eventType, selfPtr, nil)
        }
        if let ref = hotKeyRef {
            UnregisterEventHotKey(ref)
            hotKeyRef = nil
        }
        let hotKeyID = EventHotKeyID(signature: OSType(0x434C5059) /* 'CLPY' */, id: 1)
        let status = RegisterEventHotKey(UInt32(preset.keyCode), UInt32(preset.carbonModifiers), hotKeyID,
                                         GetApplicationEventTarget(), 0, &hotKeyRef)
        return status == noErr
    }
}

/// Caches source-app icons by bundle identifier.
@MainActor
final class AppIconCache {
    static let shared = AppIconCache()
    private var cache: [String: NSImage] = [:]

    func icon(forBundleID bundleID: String?) -> NSImage? {
        guard let bundleID else { return nil }
        if let hit = cache[bundleID] { return hit }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        icon.size = NSSize(width: 64, height: 64)
        cache[bundleID] = icon
        return icon
    }
}
