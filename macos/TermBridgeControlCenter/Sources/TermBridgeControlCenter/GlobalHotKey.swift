import Carbon.HIToolbox
import Foundation

enum GlobalHotKeyPreset: String, CaseIterable, Identifiable {
    case optionShiftSpace = "option_shift_space"
    case optionSpace = "option_space"
    case controlOptionSpace = "control_option_space"
    case commandShiftK = "command_shift_k"
    case disabled = "disabled"

    static let defaultsKey = "globalAgent.hotKeyPreset"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .optionShiftSpace: return "⌥⇧Space（推荐）"
        case .optionSpace: return "⌥Space"
        case .controlOptionSpace: return "⌃⌥Space"
        case .commandShiftK: return "⌘⇧K"
        case .disabled: return "关闭全局快捷键"
        }
    }

    var badge: String {
        switch self {
        case .optionShiftSpace: return "⌥⇧Space"
        case .optionSpace: return "⌥Space"
        case .controlOptionSpace: return "⌃⌥Space"
        case .commandShiftK: return "⌘⇧K"
        case .disabled: return ""
        }
    }

    var registration: (keyCode: UInt32, modifiers: UInt32)? {
        switch self {
        case .optionShiftSpace:
            return (UInt32(kVK_Space), UInt32(optionKey | shiftKey))
        case .optionSpace:
            return (UInt32(kVK_Space), UInt32(optionKey))
        case .controlOptionSpace:
            return (UInt32(kVK_Space), UInt32(controlKey | optionKey))
        case .commandShiftK:
            return (UInt32(kVK_ANSI_K), UInt32(cmdKey | shiftKey))
        case .disabled:
            return nil
        }
    }

    static var current: GlobalHotKeyPreset {
        guard let raw = UserDefaults.standard.string(forKey: defaultsKey),
              let preset = GlobalHotKeyPreset(rawValue: raw) else {
            return .optionShiftSpace
        }
        return preset
    }
}

/// System-wide shortcut using Carbon RegisterEventHotKey (no Accessibility permission required).
@MainActor
final class GlobalHotKey {
    private var eventHandler: EventHandlerRef?
    private var hotKeyRef: EventHotKeyRef?
    private var onTrigger: (() -> Void)?
    private static let signature: OSType = 0x54424741 // 'TBGA'
    private static let hotKeyID: UInt32 = 1

    func register(preset: GlobalHotKeyPreset, onTrigger: @escaping () -> Void) {
        unregister()
        self.onTrigger = onTrigger
        guard let spec = preset.registration else { return }

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let userData = Unmanaged.passUnretained(self).toOpaque()
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, eventRef, userData in
                guard let eventRef, let userData else { return noErr }
                var incoming = EventHotKeyID()
                let err = GetEventParameter(
                    eventRef,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &incoming
                )
                guard err == noErr,
                      incoming.signature == GlobalHotKey.signature,
                      incoming.id == GlobalHotKey.hotKeyID else {
                    return noErr
                }
                let manager = Unmanaged<GlobalHotKey>.fromOpaque(userData).takeUnretainedValue()
                DispatchQueue.main.async { manager.onTrigger?() }
                return noErr
            },
            1,
            &eventType,
            userData,
            &eventHandler
        )
        guard status == noErr else { return }

        let hkID = EventHotKeyID(signature: Self.signature, id: Self.hotKeyID)
        RegisterEventHotKey(
            spec.keyCode,
            spec.modifiers,
            hkID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
    }

    func unregister() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        if let eventHandler {
            RemoveEventHandler(eventHandler)
            self.eventHandler = nil
        }
        onTrigger = nil
    }

    deinit {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        if let eventHandler { RemoveEventHandler(eventHandler) }
    }
}
