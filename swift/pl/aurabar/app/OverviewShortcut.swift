import AppKit
import Carbon
import Combine

struct OverviewShortcut: Codable, Equatable {
    let keyCode: UInt16
    let modifiers: UInt32

    static let command = UInt32(cmdKey)
    static let control = UInt32(controlKey)
    static let option = UInt32(optionKey)
    static let shift = UInt32(shiftKey)
    private static let primaryModifiers = command | control | option

    var isValid: Bool {
        guard keyCode <= 127, !(54 ... 63).contains(keyCode), keyCode != UInt16(kVK_Escape),
              modifiers & Self.primaryModifiers != 0, modifiers & ~(Self.primaryModifiers | Self.shift) == 0
        else { return false }
        // These can be consumed by the system or an input method even when
        // Carbon reports a successful registration.
        let base = modifiers & ~Self.shift
        if keyCode == UInt16(kVK_Space), [Self.command, Self.control, Self.option].contains(base) {
            return false
        }
        return keyCode != UInt16(kVK_Tab) || base != Self.command
    }

    init(keyCode: UInt16, flags: NSEvent.ModifierFlags) {
        self.keyCode = keyCode
        modifiers = (flags.contains(.command) ? Self.command : 0)
            | (flags.contains(.control) ? Self.control : 0)
            | (flags.contains(.option) ? Self.option : 0)
            | (flags.contains(.shift) ? Self.shift : 0)
    }

    @MainActor var label: String {
        let marks: [(UInt32, String)] = [(Self.control, "⌃"), (Self.option, "⌥"), (Self.shift, "⇧"), (Self.command, "⌘")]
        let prefix = marks.compactMap { mask, label in modifiers & mask == 0 ? nil : label }.joined()
        return prefix + keyLabel
    }

    @MainActor private var keyLabel: String {
        switch Int(keyCode) {
        case kVK_Space: return "空格"
        case kVK_Tab: return "⇥"
        case kVK_Return, kVK_ANSI_KeypadEnter: return "↩"
        case kVK_Delete: return "⌫"
        case kVK_ForwardDelete: return "⌦"
        case kVK_LeftArrow: return "←"
        case kVK_RightArrow: return "→"
        case kVK_DownArrow: return "↓"
        case kVK_UpArrow: return "↑"
        default: break
        }
        let functionKeys = [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
                            kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20]
        if let index = functionKeys.firstIndex(of: Int(keyCode)) {
            return "F\(index + 1)"
        }
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let data = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
        else { return "键码 \(keyCode)" }
        return withExtendedLifetime(source) {
            let layoutData = Unmanaged<CFData>.fromOpaque(data).takeUnretainedValue()
            guard let bytes = CFDataGetBytePtr(layoutData) else { return "键码 \(keyCode)" }
            var deadKey: UInt32 = 0
            var length = 0
            var characters = [UniChar](repeating: 0, count: 8)
            let status = characters.withUnsafeMutableBufferPointer { buffer in
                UCKeyTranslate(
                    UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self),
                    keyCode, UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                    OptionBits(kUCKeyTranslateNoDeadKeysMask), &deadKey, buffer.count, &length, buffer.baseAddress!,
                )
            }
            let text = String(decoding: characters.prefix(length), as: UTF16.self)
                .trimmingCharacters(in: .controlCharacters)
            return status == noErr && !text.isEmpty ? text.uppercased() : "键码 \(keyCode)"
        }
    }
}

@MainActor
final class OverviewShortcutController: ObservableObject {
    static let shared = OverviewShortcutController()

    @Published private(set) var shortcut: OverviewShortcut?
    @Published private(set) var isRecording = false
    @Published private(set) var error: String?

    private static let defaultsKey = "AuraBar.overviewShortcut"
    private static let signature: OSType = 0x4155_484B // AUHK
    private var invoke: (() -> Void)?
    private var handler: EventHandlerRef?
    private var registration: (ref: EventHotKeyRef, id: UInt32)?
    private var nextID: UInt32 = 0
    private var pressed = false
    private var keyMonitor: Any?
    private var focusObserver: NSObjectProtocol?

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.defaultsKey),
           let shortcut = try? JSONDecoder().decode(OverviewShortcut.self, from: data), shortcut.isValid
        {
            self.shortcut = shortcut
        }
    }

    func start(action: @escaping () -> Void) {
        invoke = action
        restoreRegistration()
    }

    func systemDidWake() {
        pressed = false
    }

    func stop() {
        endRecording()
        unregister()
        if let handler {
            RemoveEventHandler(handler)
        }
        handler = nil
        invoke = nil
    }

    func beginRecording() {
        guard !isRecording, let window = NSApp.keyWindow else { return }
        unregister()
        error = nil
        isRecording = true
        // Only the focused settings window records keys; no global event tap.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak window] event in
            guard let self, let window, event.window === window, window.isKeyWindow, isRecording else { return event }
            return record(event) ? nil : event
        }
        focusObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: window, queue: .main,
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.cancelRecording() }
        }
    }

    func cancelRecording() {
        guard isRecording else { return }
        endRecording()
        restoreRegistration()
    }

    func clear() {
        endRecording()
        unregister()
        shortcut = nil
        error = nil
        UserDefaults.standard.removeObject(forKey: Self.defaultsKey)
    }

    private func record(_ event: NSEvent) -> Bool {
        guard !event.isARepeat else { return true }
        let candidate = OverviewShortcut(keyCode: event.keyCode, flags: event.modifierFlags)
        switch Int(event.keyCode) {
        case kVK_Escape:
            cancelRecording()
        case kVK_Delete, kVK_ForwardDelete:
            if candidate.modifiers == 0 {
                clear()
            } else {
                save(candidate)
            }
        case kVK_Tab where candidate.modifiers == 0 || candidate.modifiers == OverviewShortcut.shift:
            cancelRecording()
            return false
        default:
            save(candidate)
        }
        return true
    }

    private func save(_ candidate: OverviewShortcut) {
        guard candidate.isValid, let data = try? JSONEncoder().encode(candidate) else {
            error = "请搭配 ⌘、⌃ 或 ⌥，并避开系统常用组合键。"
            return
        }
        guard register(candidate) else { return }
        UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        shortcut = candidate
        endRecording()
    }

    private func endRecording() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
        }
        if let focusObserver {
            NotificationCenter.default.removeObserver(focusObserver)
        }
        keyMonitor = nil
        focusObserver = nil
        isRecording = false
        error = nil
    }

    private func restoreRegistration() {
        guard registration == nil, let shortcut else { return }
        _ = register(shortcut)
    }

    private func register(_ shortcut: OverviewShortcut) -> Bool {
        guard installHandler() else { return false }
        nextID &+= 1
        let id = EventHotKeyID(signature: Self.signature, id: nextID)
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            UInt32(shortcut.keyCode), shortcut.modifiers, id, GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &ref,
        )
        guard status == noErr, let ref else {
            error = status == OSStatus(eventHotKeyExistsErr) ? "该快捷键已被占用，原设置未更改。" : "无法注册快捷键。"
            return false
        }
        registration = (ref, nextID)
        error = nil
        return true
    }

    private func unregister() {
        if let registration {
            UnregisterEventHotKey(registration.ref)
        }
        registration = nil
        pressed = false
    }

    private nonisolated static let handleCarbonEvent: EventHandlerUPP = { _, event, context in
        guard let event, let context else { return OSStatus(eventNotHandledErr) }
        var hotkey = EventHotKeyID()
        guard GetEventParameter(
            event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
            MemoryLayout<EventHotKeyID>.size, nil, &hotkey,
        ) == noErr else { return OSStatus(eventNotHandledErr) }
        let (signature, id, kind) = (hotkey.signature, hotkey.id, GetEventKind(event))
        let controller = Unmanaged<OverviewShortcutController>.fromOpaque(context).takeUnretainedValue()
        return MainActor.assumeIsolated { controller.handle(signature: signature, id: id, kind: kind) }
    }

    private func installHandler() -> Bool {
        guard handler == nil else { return true }
        var watched = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
        ]
        let status = watched.withUnsafeMutableBufferPointer { buffer in
            InstallEventHandler(
                GetApplicationEventTarget(), Self.handleCarbonEvent, buffer.count, buffer.baseAddress,
                Unmanaged.passUnretained(self).toOpaque(), &handler,
            )
        }
        guard status == noErr, handler != nil else {
            error = "无法监听全局快捷键。"
            return false
        }
        return true
    }

    private func handle(signature: OSType, id: UInt32, kind: UInt32) -> OSStatus {
        guard signature == Self.signature, registration?.id == id else { return OSStatus(eventNotHandledErr) }
        if kind == UInt32(kEventHotKeyReleased) {
            pressed = false
        } else if kind == UInt32(kEventHotKeyPressed), !pressed {
            pressed = true
            // Leave the Carbon dispatch before AppKit changes key windows.
            DispatchQueue.main.async { [weak self] in
                guard let self, registration?.id == id, !self.isRecording else { return }
                invoke?()
            }
        }
        return noErr
    }
}
