import Carbon
import OSLog

final class WorkspaceHotkeys {
    enum Action: Equatable {
        case cycleSpaces
        case switchToSpace(Int)
        case moveWindowToSpace(Int)
    }

    struct Binding {
        let key: UInt32
        let modifiers: UInt32
        let action: Action
    }

    static let bindings: [Binding] = {
        let digits = [kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5,
                      kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9]
        return [Binding(key: UInt32(kVK_Tab), modifiers: UInt32(optionKey), action: .cycleSpaces)]
            + digits.enumerated().flatMap { index, key in
                [
                    Binding(key: UInt32(key), modifiers: UInt32(optionKey), action: .switchToSpace(index + 1)),
                    Binding(key: UInt32(key), modifiers: UInt32(optionKey | shiftKey),
                            action: .moveWindowToSpace(index + 1))
                ]
            }
    }()

    private static let signature: OSType = 0x53705773 // SpWs
    private let log = Logger(subsystem: Constants.AppInfo.bundleId, category: "workspaceHotkeys")
    private let onAction: (Action) -> Void
    private var handler: EventHandlerRef?
    private var registered: [UInt32: EventHotKeyRef] = [:]

    init(onAction: @escaping (Action) -> Void) {
        self.onAction = onAction
    }

    deinit {
        stop()
    }

    /// Register exact chords with macOS so unrelated keyboard events never enter this handler.
    func start() {
        guard handler == nil else { return }
        var releaseEvent = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                         eventKind: UInt32(kEventHotKeyReleased))
        let target = GetEventDispatcherTarget()
        let handlerStatus = InstallEventHandler(target, Self.handleRelease, 1, &releaseEvent,
                                                Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard handlerStatus == noErr else {
            log.error("Could not install workspace shortcut handler (OSStatus \(handlerStatus))")
            return
        }

        for (index, binding) in Self.bindings.enumerated() {
            let id = UInt32(index + 1)
            var hotKey: EventHotKeyRef?
            let status = RegisterEventHotKey(binding.key, binding.modifiers,
                                             EventHotKeyID(signature: Self.signature, id: id),
                                             target, 0, &hotKey)
            guard status == noErr, let hotKey else {
                log.error("Could not register workspace shortcut \(id) (OSStatus \(status))")
                continue
            }
            registered[id] = hotKey
        }
    }

    func stop() {
        for hotKey in registered.values {
            UnregisterEventHotKey(hotKey)
        }
        registered.removeAll()
        if let handler {
            RemoveEventHandler(handler)
            self.handler = nil
        }
    }

    private static let handleRelease: EventHandlerUPP = { _, event, context in
        guard let event, let context else { return OSStatus(eventNotHandledErr) }
        var id = EventHotKeyID()
        let status = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                       EventParamType(typeEventHotKeyID), nil,
                                       MemoryLayout<EventHotKeyID>.size, nil, &id)
        guard status == noErr, id.signature == signature else { return OSStatus(eventNotHandledErr) }

        let shortcuts = Unmanaged<WorkspaceHotkeys>.fromOpaque(context).takeUnretainedValue()
        let bindingID = id.id
        guard shortcuts.registered[bindingID] != nil else { return OSStatus(eventNotHandledErr) }
        let action = bindings[Int(bindingID) - 1].action
        DispatchQueue.main.async { [weak shortcuts] in
            guard let shortcuts, shortcuts.registered[bindingID] != nil else { return }
            shortcuts.onAction(action)
        }
        return noErr
    }
}
