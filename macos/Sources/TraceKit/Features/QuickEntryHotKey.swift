import Carbon
import Foundation
import Observation

enum CaptureKey: String, CaseIterable, Identifiable {
    case n, j, k, t, space
    var id: Self { self }
    var title: String { self == .space ? "Пробел" : rawValue.uppercased() }
    var code: UInt32 {
        switch self {
        case .n: UInt32(kVK_ANSI_N)
        case .j: UInt32(kVK_ANSI_J)
        case .k: UInt32(kVK_ANSI_K)
        case .t: UInt32(kVK_ANSI_T)
        case .space: UInt32(kVK_Space)
        }
    }
}

enum CaptureModifiers: String, CaseIterable, Identifiable {
    case controlOption, commandOption, commandShift
    var id: Self { self }
    var title: String {
        switch self {
        case .controlOption: "⌃⌥"
        case .commandOption: "⌥⌘"
        case .commandShift: "⇧⌘"
        }
    }
    var mask: UInt32 {
        switch self {
        case .controlOption: UInt32(controlKey | optionKey)
        case .commandOption: UInt32(cmdKey | optionKey)
        case .commandShift: UInt32(cmdKey | shiftKey)
        }
    }
}

struct CaptureShortcut: Equatable {
    var key = CaptureKey.n
    var modifiers = CaptureModifiers.controlOption
    var title: String { modifiers.title + " " + key.title }
}

enum ShortcutError: Error { case conflict, registration }

@MainActor protocol HotKeyRegistration: AnyObject {
    func replace(with shortcut: CaptureShortcut, action: @escaping @MainActor () -> Void) throws
    func unregister()
}

@MainActor final class CarbonHotKeyRegistration: HotKeyRegistration {
    private static let signature: OSType = 0x54726365
    private var reference: EventHotKeyRef?
    private var eventHandler: EventHandlerRef?
    private var nextID: UInt32 = 0
    private var activeID: UInt32?
    private var action: (@MainActor () -> Void)?

    func replace(with shortcut: CaptureShortcut, action: @escaping @MainActor () -> Void) throws {
        if eventHandler == nil {
            var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
                guard let event, let context else { return OSStatus(eventNotHandledErr) }
                var key = EventHotKeyID()
                let status = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                               EventParamType(typeEventHotKeyID), nil,
                                               MemoryLayout<EventHotKeyID>.size, nil, &key)
                guard status == noErr else { return status }
                let owner = Unmanaged<CarbonHotKeyRegistration>.fromOpaque(context).takeUnretainedValue()
                return MainActor.assumeIsolated { owner.fire(key) }
            }, 1, &type, Unmanaged.passUnretained(self).toOpaque(), &eventHandler)
            guard status == noErr else { throw ShortcutError.registration }
        }
        nextID &+= 1
        var candidate: EventHotKeyRef?
        let status = RegisterEventHotKey(shortcut.key.code, shortcut.modifiers.mask,
                                        EventHotKeyID(signature: Self.signature, id: nextID),
                                        GetApplicationEventTarget(), UInt32(kEventHotKeyExclusive), &candidate)
        if status == eventHotKeyExistsErr { throw ShortcutError.conflict }
        guard status == noErr, let candidate else { throw ShortcutError.registration }
        if let reference { UnregisterEventHotKey(reference) }
        reference = candidate
        activeID = nextID
        self.action = action
    }

    func unregister() {
        if let reference { UnregisterEventHotKey(reference) }
        if let eventHandler { RemoveEventHandler(eventHandler) }
        reference = nil
        eventHandler = nil
        activeID = nil
        action = nil
    }

    private func fire(_ key: EventHotKeyID) -> OSStatus {
        guard key.signature == Self.signature, key.id == activeID else { return OSStatus(eventNotHandledErr) }
        action?()
        return noErr
    }
}

@MainActor @Observable
final class QuickEntryHotKey {
    let available: Bool
    var proposed: CaptureShortcut
    private(set) var active: CaptureShortcut?
    private(set) var error: String?
    private let preferences: UserDefaults?
    private let registrar: any HotKeyRegistration
    private var started = false
    private var action: (@MainActor () -> Void)?

    init(preferences: UserDefaults?, registrar: any HotKeyRegistration, enabled: Bool? = nil) {
        self.preferences = preferences
        self.registrar = registrar
        available = enabled ?? (preferences != nil)
        let key = preferences?.string(forKey: "trace.capture.key").flatMap(CaptureKey.init(rawValue:))
        let modifiers = preferences?.string(forKey: "trace.capture.modifiers").flatMap(CaptureModifiers.init(rawValue:))
        proposed = CaptureShortcut(key: key ?? .n, modifiers: modifiers ?? .controlOption)
    }

    func start(action: @escaping @MainActor () -> Void) {
        self.action = action
        guard !started else { return }
        started = true
        if available, preferences?.bool(forKey: "trace.capture.enabled") == true { apply() }
    }

    func apply() {
        guard available, active != proposed else { return }
        do {
            try registrar.replace(with: proposed) { [weak self] in self?.action?() }
            active = proposed
            error = nil
            preferences?.set(true, forKey: "trace.capture.enabled")
            preferences?.set(proposed.key.rawValue, forKey: "trace.capture.key")
            preferences?.set(proposed.modifiers.rawValue, forKey: "trace.capture.modifiers")
        } catch ShortcutError.conflict {
            error = "Сочетание уже используется. Выберите другое."
        } catch {
            self.error = "Не удалось зарегистрировать сочетание."
        }
    }

    func disable() {
        close()
        error = nil
        preferences?.set(false, forKey: "trace.capture.enabled")
    }

    func close() {
        registrar.unregister()
        active = nil
    }
}
