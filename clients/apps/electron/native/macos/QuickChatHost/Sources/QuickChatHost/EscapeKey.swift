import AppKit
import Carbon.HIToolbox

/// Esc in any app while it is registered, as a hot key: the app in front
/// keeps the keyboard, and no permission is needed. Other apps do not get Esc
/// meanwhile.
@MainActor
final class EscapeKey {
    /// The Carbon calls: tests replace them.
    struct System {
        var install: (_ handler: EventHandlerUPP, _ context: UnsafeMutableRawPointer, _ out: inout EventHandlerRef?) -> OSStatus
        var register: (_ keyCode: UInt32, _ modifiers: UInt32, _ id: EventHotKeyID, _ out: inout EventHotKeyRef?) -> OSStatus
        var unregister: (EventHotKeyRef) -> Void
        var remove: (EventHandlerRef) -> Void

        @MainActor static let carbon = System(
            install: { handler, context, out in
                var pressed = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
                return InstallEventHandler(GetApplicationEventTarget(), handler, 1, &pressed, context, &out)
            },
            register: { keyCode, modifiers, id, out in
                RegisterEventHotKey(keyCode, modifiers, id, GetApplicationEventTarget(), 0, &out)
            },
            unregister: { _ = UnregisterEventHotKey($0) },
            remove: { _ = RemoveEventHandler($0) }
        )
    }

    /// 'QCUA', 1.
    nonisolated static let id = EventHotKeyID(signature: 0x5143_5541, id: 1)

    private let onPress: () -> Void
    private let system: System
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var registeredSkydive: Bool?

    init(system: System = .carbon, onPress: @escaping () -> Void) {
        self.system = system
        self.onPress = onPress
    }

    isolated deinit {
        unregister()
    }

    /// Whether the emergency stop hot key is now registered (bare Esc normally, Ctrl+Option+End in Skydive mode
    /// so injected Esc presses never self-stop); a failed step undoes the others.
    func register(skydive: Bool = false) -> Bool {
        if hotKey != nil {
            if registeredSkydive == skydive { return true }
            unregister()
        }
        let installed = system.install({ _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var pressed = EventHotKeyID()
            let read = GetEventParameter(
                event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                MemoryLayout<EventHotKeyID>.size, nil, &pressed
            )
            guard read == noErr, EscapeKey.matches(pressed) else { return OSStatus(eventNotHandledErr) }
            let key = Unmanaged<EscapeKey>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { key.pressed() }
            return noErr
        }, Unmanaged.passUnretained(self).toOpaque(), &handler)
        let keyCode = skydive ? UInt32(kVK_End) : UInt32(kVK_Escape)
        let modifiers = skydive ? UInt32(controlKey | optionKey) : 0
        guard installed == noErr, handler != nil,
              system.register(keyCode, modifiers, Self.id, &hotKey) == noErr, hotKey != nil
        else {
            unregister()
            return false
        }
        registeredSkydive = skydive
        return true
    }

    func unregister() {
        if let hotKey { system.unregister(hotKey) }
        if let handler { system.remove(handler) }
        hotKey = nil
        handler = nil
        registeredSkydive = nil
    }

    /// The hot key's id says it is this Esc.
    nonisolated static func matches(_ pressed: EventHotKeyID) -> Bool {
        pressed.signature == id.signature && pressed.id == id.id
    }

    func pressed() {
        onPress()
    }
}
