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
    @MainActor
    private final class CallbackBox {
        weak var manager: CarbonHotKeyManager?

        init(manager: CarbonHotKeyManager) {
            self.manager = manager
        }
    }

    private struct TeardownResources: @unchecked Sendable {
        let hotKeyRefs: [EventHotKeyRef]
        let eventHandlerRef: EventHandlerRef?
        let callbackBoxPointer: UnsafeMutableRawPointer?

        var isEmpty: Bool {
            hotKeyRefs.isEmpty && eventHandlerRef == nil && callbackBoxPointer == nil
        }

        func releaseAllOnMainThread() {
            for ref in hotKeyRefs {
                UnregisterEventHotKey(ref)
            }
            if let eventHandlerRef {
                RemoveEventHandler(eventHandlerRef)
            }
            if let callbackBoxPointer {
                Unmanaged<CallbackBox>.fromOpaque(callbackBoxPointer).release()
            }
        }
    }

    nonisolated private static let signature: OSType = 0x534E5053 // 'SNPS'
    private static let logger = Logger(subsystem: "com.vanxq.SnapSeal", category: "CarbonHotKeyManager")

    nonisolated(unsafe) private var eventHandlerRef: EventHandlerRef?
    nonisolated(unsafe) private var hotKeyRefs: [EventHotKeyRef] = []
    nonisolated(unsafe) private var callbackBoxPointer: UnsafeMutableRawPointer?
    private let onAction: @MainActor (GlobalHotKeyAction) -> Void

    init(onAction: @escaping @MainActor (GlobalHotKeyAction) -> Void) {
        self.onAction = onAction
    }

    deinit {
        let resources = TeardownResources(
            hotKeyRefs: hotKeyRefs,
            eventHandlerRef: eventHandlerRef,
            callbackBoxPointer: callbackBoxPointer
        )
        guard !resources.isEmpty else { return }

        if Thread.isMainThread {
            resources.releaseAllOnMainThread()
        } else {
            DispatchQueue.main.async {
                resources.releaseAllOnMainThread()
            }
        }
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
                return OSStatus(eventNotHandledErr)
            }

            guard hotKeyID.signature == CarbonHotKeyManager.signature,
                  let action = GlobalHotKeyAction(rawValue: hotKeyID.id) else {
                return OSStatus(eventNotHandledErr)
            }

            let box = Unmanaged<CallbackBox>.fromOpaque(userData).takeUnretainedValue()
            let handled = MainActor.assumeIsolated { () -> Bool in
                guard let manager = box.manager else { return false }
                manager.onAction(action)
                return true
            }
            return handled ? noErr : OSStatus(eventNotHandledErr)
        }

        let box = CallbackBox(manager: self)
        let userData = Unmanaged.passRetained(box).toOpaque()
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
            Unmanaged<CallbackBox>.fromOpaque(userData).release()
            Self.logger.warning(
                "Failed to install Carbon hotkey event handler (OSStatus=\(installStatus)). Global hotkeys will be unavailable."
            )
            return
        }

        eventHandlerRef = installedHandler
        callbackBoxPointer = userData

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

        if hotKeyRefs.isEmpty {
            unregisterAll()
        }
    }

    func unregisterAll() {
        let resources = TeardownResources(
            hotKeyRefs: hotKeyRefs,
            eventHandlerRef: eventHandlerRef,
            callbackBoxPointer: callbackBoxPointer
        )
        hotKeyRefs.removeAll()
        eventHandlerRef = nil
        callbackBoxPointer = nil
        resources.releaseAllOnMainThread()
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
