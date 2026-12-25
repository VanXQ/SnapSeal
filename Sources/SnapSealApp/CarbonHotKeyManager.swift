import Carbon
import Foundation
import os

public enum GlobalHotKeyAction: UInt32, Sendable {
    case capture = 1 // ⌥C
    case pin = 2     // ⌥V
}

/// Registers strictly the two global hotkeys (⌥C capture, ⌥V pin) via Carbon Event Manager
/// so zero Accessibility permission is required.
@MainActor
final class CarbonHotKeyManager {
    nonisolated private static let signature: OSType = 0x534E5053 // 'SNPS'
    private static let logger = Logger(subsystem: "com.vanxq.SnapSeal", category: "CarbonHotKeyManager")

    private var eventHandlerRef: EventHandlerRef?
    private var hotKeyRefs: [EventHotKeyRef] = []
    private let onAction: @MainActor (GlobalHotKeyAction) -> Void

    init(onAction: @escaping @MainActor (GlobalHotKeyAction) -> Void) {
        self.onAction = onAction
    }

    func registerDefaults() {
        unregisterAll()

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let handlerUPP: EventHandlerUPP = { _, event, userData -> OSStatus in
            guard let event, let userData else {
                return OSStatus(eventNotHandledErr)
            }

            var hotKeyID = EventHotKeyID()
            let paramStatus = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID
            )
            guard paramStatus == noErr else {
                return paramStatus
            }

            guard hotKeyID.signature == CarbonHotKeyManager.signature,
                  let action = GlobalHotKeyAction(rawValue: hotKeyID.id) else {
                return OSStatus(eventNotHandledErr)
            }

            let manager = Unmanaged<CarbonHotKeyManager>.fromOpaque(userData).takeUnretainedValue()
            MainActor.assumeIsolated {
                manager.onAction(action)
            }
            return noErr
        }

        let userData = Unmanaged.passUnretained(self).toOpaque()
        var installedHandler: EventHandlerRef?
        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            handlerUPP,
            1,
            &eventType,
            userData,
            &installedHandler
        )

        guard installStatus == noErr, let installedHandler else {
            Self.logger.warning(
                "Failed to install Carbon hotkey event handler (OSStatus=\(installStatus)). Global hotkeys will be unavailable."
            )
            return
        }

        eventHandlerRef = installedHandler

        registerHotKey(
            keyCode: UInt32(kVK_ANSI_C),
            modifiers: UInt32(optionKey),
            action: .capture,
            description: "⌥C"
        )
        registerHotKey(
            keyCode: UInt32(kVK_ANSI_V),
            modifiers: UInt32(optionKey),
            action: .pin,
            description: "⌥V"
        )
    }

    func unregisterAll() {
        for ref in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()

        if let handlerRef = eventHandlerRef {
            RemoveEventHandler(handlerRef)
            eventHandlerRef = nil
        }
    }

    private func registerHotKey(
        keyCode: UInt32,
        modifiers: UInt32,
        action: GlobalHotKeyAction,
        description: String
    ) {
        let hotKeyID = EventHotKeyID(signature: Self.signature, id: action.rawValue)
        var hotKeyRef: EventHotKeyRef?
        let status = RegisterEventHotKey(
            keyCode,
            modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )

        if status == noErr, let hotKeyRef {
            hotKeyRefs.append(hotKeyRef)
        } else {
            Self.logger.warning(
                "Failed to register global hotkey \(description, privacy: .public) (OSStatus=\(status)). Another application may already own it."
            )
        }
    }
}
