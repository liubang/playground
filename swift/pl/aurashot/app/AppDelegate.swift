import AppKit

/// Wires up the app at launch: the status item, the global hotkeys from
/// Settings (re-registered live when the user edits them), the capture
/// session controller and the settings window.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItemController: StatusItemController?
    private let hotKeyManager = HotKeyManager.shared
    private let sessionController = CaptureSessionController()

    private var captureAction: (() -> Void)?
    private var ocrAction: (() -> Void)?
    private var scrollingAction: (() -> Void)?

    func applicationDidFinishLaunching(_: Notification) {
        captureAction = { [weak self] in
            Task { @MainActor in
                self?.sessionController.begin(mode: .normal)
            }
        }
        ocrAction = { [weak self] in
            Task { @MainActor in
                self?.sessionController.begin(mode: .ocr)
            }
        }
        scrollingAction = { [weak self] in
            Task { @MainActor in
                self?.sessionController.begin(mode: .scrolling)
            }
        }

        statusItemController = StatusItemController(
            onCapture: { [weak self] in self?.captureAction?() },
            onOCR: { [weak self] in self?.ocrAction?() },
            onScrollingCapture: { [weak self] in self?.scrollingAction?() },
            onPinClipboard: { PinWindowController.pinFromClipboard() },
            onSettings: { SettingsWindowController.shared.show() },
            onRetryHotkeys: { [weak self] in self?.applyHotkeys() },
        )

        // ⌘⇧X — region capture; ⌘⇧O — capture + OCR; ⌘⇧S — scrolling
        // capture. All combos come from Settings and are re-registered live.
        // The hotkey recorder suspends registrations while it listens; resume
        // re-applies whatever Settings holds at that point.
        hotKeyManager.onResumeNeeded = { [weak self] in
            Task { @MainActor in self?.applyHotkeys() }
        }
        applyHotkeys()
        Settings.shared.onHotkeysChanged = { [weak self] in
            self?.applyHotkeys()
        }
        #if AURASHOT_E2E
            ScrollingCaptureE2E.startIfRequested()
            P0E2E.startIfRequested()
        #endif
    }

    private func applyHotkeys() {
        guard let captureAction, let ocrAction, let scrollingAction else { return }
        hotKeyManager.unregisterAll()
        let settings = Settings.shared
        let registeredCapture = hotKeyManager.register(
            keyCode: settings.captureCombo.keyCode,
            carbonModifiers: settings.captureCombo.carbonModifiers,
            action: captureAction,
        )
        let registeredOCR = hotKeyManager.register(
            keyCode: settings.ocrCombo.keyCode,
            carbonModifiers: settings.ocrCombo.carbonModifiers,
            action: ocrAction,
        )
        let registeredScrolling = hotKeyManager.register(
            keyCode: settings.scrollingCombo.keyCode,
            carbonModifiers: settings.scrollingCombo.carbonModifiers,
            action: scrollingAction,
        )
        let allRegistered = registeredCapture && registeredOCR && registeredScrolling
        if !allRegistered {
            NSLog("AuraShot: hotkey registration failed (capture: \(registeredCapture), ocr: \(registeredOCR), scrolling: \(registeredScrolling)) — occupied by another app?")
        }
        // Design §6.4: surface conflicts in the menu bar, not just the
        // console — a failed registration is otherwise indistinguishable
        // from "the app is dead" to the user.
        statusItemController?.setHotkeyWarningVisible(!allRegistered)
        statusItemController?.refreshShortcutTitles()
    }
}
