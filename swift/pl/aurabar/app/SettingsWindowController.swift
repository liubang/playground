import AppKit
import SwiftUI

/// Owns the standalone settings window. Created lazily on first use and
/// kept alive afterwards (close = hide), so reopening is instant and
/// keeps the selected tab.
@MainActor
final class SettingsWindowController {
    static let shared = SettingsWindowController()

    private var window: NSWindow?

    func owns(_ candidate: NSWindow?) -> Bool {
        guard let window else { return false }
        return candidate === window
    }

    func show() {
        let savedFrame = window?.frame
        let preferredContent = NSRect(origin: .zero, size: SettingsView.preferredSize)
        if window == nil {
            let window = NSWindow(
                contentRect: preferredContent,
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false,
            )
            window.title = "AuraBar 设置"
            // Let our themed content run flush under a transparent
            // titlebar, System Settings style.
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            let host = NSHostingController(rootView: SettingsView().modifier(ThemedAppearance()))
            // AppKit owns the size; changing tabs or preview layout must not resize the window.
            host.sizingOptions = []
            window.contentViewController = host
            window.isReleasedWhenClosed = false
            self.window = window
        }
        guard let window else { return }
        // The hosting view's initial frame isn't reliable before the first show.
        // On later shows, preserve the size the user last chose.
        let desiredFrame = savedFrame ?? window.frameRect(forContentRect: preferredContent)
        fitOnMouseScreen(window, desiredFrame: desiredFrame)
        // Activate BEFORE ordering the window, and one runloop pass
        // later: the action fires while the status-item menu is still
        // being torn down, which closes by re-activating the previous
        // app — an activation request made right now loses that race and
        // the window never becomes key (the "click the gear twice" bug).
        DispatchQueue.main.async {
            // Same user-activation-policy workaround as the popover —
            // see StatusItemController.showPopover. The modern
            // activate() loses the race to the app that re-takes focus
            // when the status-item menu closes.
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        }
    }

    /// Center on the screen containing the menu bar the user clicked, without
    /// overlapping the Dock or making controls unreachable on a smaller display.
    private func fitOnMouseScreen(_ window: NSWindow, desiredFrame: NSRect) {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        let minimum = SettingsView.minimumSize
        guard let visible = screen?.visibleFrame else {
            window.contentMinSize = minimum
            window.setFrame(desiredFrame, display: window.isVisible)
            return
        }
        let available = window.contentRect(forFrameRect: visible).size
        window.contentMinSize = NSSize(
            width: max(0, min(minimum.width, available.width)),
            height: max(0, min(minimum.height, available.height)),
        )
        let minimumFrame = window.frameRect(forContentRect: NSRect(origin: .zero, size: minimum))
        let fitted = Self.fittedFrame(for: desiredFrame.size, minimum: minimumFrame.size, in: visible)
        window.setFrame(fitted, display: window.isVisible)
    }

    nonisolated static func fittedFrame(for size: NSSize, minimum: NSSize, in visible: NSRect) -> NSRect {
        let width = min(max(size.width, minimum.width), visible.width)
        let height = min(max(size.height, minimum.height), visible.height)
        return NSRect(x: visible.midX - width / 2, y: visible.midY - height / 2, width: width, height: height)
    }
}
