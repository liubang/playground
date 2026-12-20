import AppKit
import Carbon.HIToolbox
import Combine
import CoreGraphics
import SwiftUI

/// Posted before a controller shows its popover; every other controller
/// closes its own, so at most one popover is open at a time.
extension Notification.Name {
    static let statusItemPopoverWillShow = Notification.Name("AuraBar.statusItemPopoverWillShow")
    /// Posted by popover content asking for its own popover to close
    /// (e.g. after opening an external app). Every controller closes
    /// its popover — at most one is open at a time per willShow.
    static let statusItemPopoverCloseRequest = Notification.Name("AuraBar.statusItemPopoverCloseRequest")
}

/// Hosts one module's presence in the menu bar: an AppKit NSStatusItem
/// (individually toggleable, cmd-draggable with a persistent position
/// like Stats) plus an NSPopover embedding the module's SwiftUI content.
///
/// Deliberately avoids SwiftUI's MenuBarExtra: its `isInserted` binding
/// spins the main runloop rebuilding the application menu on macOS 26
/// (100% CPU), and the status items never even appear.
///
/// Behavior: .transient is unusable here — it closes the popover on ANY
/// keyboard event routed elsewhere, including AuraClip's global capture
/// hotkey (the key event goes to the hotkey target, counts as
/// "interaction outside the popover", and the popover is gone before
/// AuraClip can freeze it into a screenshot). .applicationDefined gives
/// us full manual control, and dismissal is already covered:
///
/// - clicks outside the popover: the global mouse monitor below (this
///   also covers "windowless" targets like the Finder desktop, which
///   .transient itself famously misses);
/// - ESC: the local key monitor;
/// - app deactivation without a click (⌘Tab, Spotlight, another app
///   activating): the didResignActive observer.
///
/// The popover is meant to survive another app's *keyboard-only* events
/// so screen-capture tools can include it; everything the user perceives
/// as "I moved on" still closes it.
@MainActor
final class StatusItemController: NSObject {
    private let autosaveName: String
    private var statusItem: NSStatusItem?
    private let popover = NSPopover()
    private let viewport = PopoverViewport()
    private var reading: StatusItemReading?
    private var fallbackAnchor: NSPanel?
    var makeContextMenu: (() -> NSMenu)?

    /// Reset any nested navigation before presenting the popover again.
    var onPopoverWillShow: (() -> Void)?
    private var observers: [NSObjectProtocol] = []
    private var clickGuard = PopoverClickGuard()
    /// Global mouse-down monitor, installed only while the popover shows.
    private var clickMonitor: Any?
    /// Local clicks in Settings and ESC, only while the popover shows.
    private var localMonitor: Any?

    /// Called with `true` when the popover opens and `false` when it
    /// closes (by any path). Stores use this to pause work that only
    /// matters while visible. Reports are deduplicated by popoverOpen,
    /// so redundant or asynchronously reordered close paths (e.g. the
    /// willShow broadcast landing after the open report) can't corrupt
    /// the listener's open-count.
    var onPopoverVisibilityChange: ((Bool) -> Void)?

    private var popoverOpen = false

    private func reportVisibility(_ open: Bool) {
        guard popoverOpen != open else { return }
        popoverOpen = open
        onPopoverVisibilityChange?(open)
    }

    init(autosaveName: String, content: some View) {
        self.autosaveName = autosaveName
        super.init()

        let root = StatusPopoverRoot(viewport: viewport, content: content) { [weak popover] scheme in
            // SwiftUI's preferred scheme also styles its content, but AppKit
            // owns the actual window material and chevron.
            popover?.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        }
        let host = NSHostingController(rootView: root)
        host.sizingOptions = .preferredContentSize
        popover.behavior = .applicationDefined
        popover.contentViewController = host

        let center = NotificationCenter.default
        // Another module's popover is opening — close ours.
        let willShow = center.addObserver(
            forName: .statusItemPopoverWillShow,
            object: nil,
            queue: .main,
        ) { [weak self] note in
            guard let sender = note.object as? StatusItemController, sender !== self else { return }
            MainActor.assumeIsolated { self?.closePopover() }
        }
        // Content asked for dismissal (e.g. it opened an external app
        // and a popover left floating above it would be in the way).
        let closeRequest = center.addObserver(
            forName: .statusItemPopoverCloseRequest,
            object: nil,
            queue: .main,
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.closePopover() }
        }
        // Deactivation without a click (⌘Tab, Spotlight, anything that
        // activates another app). Clicks are already handled by the
        // global mouse monitor; this catches the rest so a popover
        // can't linger above a newly active app. Screenshot tools are
        // unaffected: by the time they activate, their frozen snapshot
        // and geometry are already taken.
        let focusLoss = center.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main,
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.dismissAfterFocusLoss() }
        }
        // Popover closed by any path (transient behavior, toggle, monitor)
        // — drop the monitors and report with it.
        let didClose = center.addObserver(
            forName: NSPopover.didCloseNotification,
            object: popover,
            queue: .main,
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.popover.isShown else { return }
                self.stopMonitors()
                self.releaseFallbackAnchor()
                self.reportVisibility(false)
            }
        }
        let screensChanged = center.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main,
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.popover.isShown else { return }
                self.repositionFallbackAnchor()
                self.updateHeightBudget()
            }
        }
        observers = [willShow, closeRequest, focusLoss, didClose, screensChanged]
    }

    deinit {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func setReading(_ reading: StatusItemReading) {
        self.reading = reading
        if let button = statusItem?.button {
            reading.apply(to: button)
        }
    }

    func setItemVisible(_ visible: Bool) {
        if visible, statusItem == nil {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            item.autosaveName = autosaveName
            item.button?.target = self
            item.button?.action = #selector(statusItemPressed)
            _ = item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
            statusItem = item
            if let button = item.button {
                reading?.apply(to: button)
            }
        } else if !visible, let item = statusItem {
            if fallbackAnchor == nil {
                closePopover()
            }
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
            clickGuard = PopoverClickGuard()
        }
    }

    // MARK: - Popover

    @objc private func statusItemPressed() {
        guard let button = statusItem?.button else { return }
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || (event?.type == .leftMouseUp && event?.modifierFlags.contains(.control) == true) {
            guard let menu = makeContextMenu?() else { return }
            NotificationCenter.default.post(name: .statusItemPopoverCloseRequest, object: nil)
            let y = button.isFlipped ? button.bounds.maxY : button.bounds.minY
            menu.popUp(positioning: nil, at: NSPoint(x: button.bounds.minX, y: y), in: button)
            return
        }
        if popover.isShown {
            closePopover()
            return
        }
        let number = event?.type == .leftMouseUp ? Self.mouseEventNumber(event) : nil
        guard !clickGuard.consumeMouseUp(number: number, at: event?.timestamp ?? 0) else { return }
        showPopover(from: button)
    }

    func toggleFromShortcut() {
        if popover.isShown {
            closePopover()
        } else {
            showOverview()
        }
    }

    func showOverview() {
        guard !popover.isShown else { return }
        let pointer = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) }) ?? NSScreen.main else { return }
        if statusItem?.isVisible == true, let button = statusItem?.button, let frame = buttonScreenFrame,
           button.window?.occlusionState.contains(.visible) == true,
           ShortcutPopoverAnchor.canUseButton(
               frame, on: screen.frame, visible: screen.visibleFrame,
               topAreas: [screen.auxiliaryTopLeftArea, screen.auxiliaryTopRightArea].compactMap(\.self),
           )
        {
            showPopover(from: button)
            if popover.isShown {
                return
            }
        }
        showPopover(from: makeFallbackAnchor(on: screen))
    }

    private func showPopover(from anchor: NSView) {
        NotificationCenter.default.post(name: .statusItemPopoverWillShow, object: self)
        onPopoverWillShow?()
        updateHeightBudget()
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
        guard popover.isShown else {
            releaseFallbackAnchor()
            return
        }
        // A status-item action arrives via the system status-bar process.
        // Activate before making the popover key so its controls work on the first click.
        NSApp.activate(ignoringOtherApps: true)
        popover.contentViewController?.view.window?.makeKey()
        guard popover.isShown else { return }
        startMonitors()
        reportVisibility(true)
    }

    private func closePopover() {
        if popover.isShown {
            popover.performClose(nil)
        }
        stopMonitors()
        releaseFallbackAnchor()
        reportVisibility(false)
    }

    private func makeFallbackAnchor(on screen: NSScreen) -> NSView {
        let panel = NSPanel(
            contentRect: ShortcutPopoverAnchor.frame(in: screen.visibleFrame, safeTop: screen.frame.maxY - screen.safeAreaInsets.top),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false,
        )
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        let anchor = NSView(frame: NSRect(x: 0, y: 0, width: 1, height: 1))
        panel.contentView = anchor
        fallbackAnchor = panel
        panel.orderFrontRegardless()
        return anchor
    }

    private func releaseFallbackAnchor() {
        let panel = fallbackAnchor
        fallbackAnchor = nil
        panel?.close()
    }

    private func repositionFallbackAnchor() {
        guard let panel = fallbackAnchor, let screen = panel.screen ?? NSScreen.main else { return }
        let frame = ShortcutPopoverAnchor.frame(in: screen.visibleFrame, safeTop: screen.frame.maxY - screen.safeAreaInsets.top)
        panel.setFrame(frame, display: false)
    }

    private func updateHeightBudget() {
        guard let frame = fallbackAnchor?.frame ?? buttonScreenFrame else { return }
        let anchor = CGPoint(x: frame.midX, y: frame.midY)
        // NSScreen.frame contains the menu bar, unlike visibleFrame.
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(anchor) }) ?? statusItem?.button?.window?.screen else { return }
        let next = PanelMetrics.heightBudget(anchorBottom: frame.minY, visibleBottom: screen.visibleFrame.minY)
        if viewport.heightBudget != next {
            viewport.heightBudget = next
        }
    }

    private var buttonScreenFrame: CGRect? {
        guard let button = statusItem?.button, let window = button.window, window.isVisible else { return nil }
        return window.convertToScreen(button.convert(button.bounds, to: nil))
    }

    private static func mouseEventNumber(_ event: NSEvent?) -> Int64? {
        guard let event else { return nil }
        let number = event.cgEvent?.getIntegerValueField(.mouseEventNumber) ?? 0
        if number > 0 {
            return number
        }
        return event.eventNumber > 0 ? Int64(event.eventNumber) : nil
    }

    private func dismissAfterFocusLoss() {
        guard popover.isShown else { return }
        // A left press on the status button may deactivate us before the
        // button action fires. Keyboard-only focus changes still dismiss.
        if NSEvent.pressedMouseButtons & 1 != 0 {
            if PopoverClickGuard.hitsButton(NSEvent.mouseLocation, frame: buttonScreenFrame) {
                return
            }
            if let event = NSApp.currentEvent, event.type == .leftMouseDown {
                clickGuard.recordMouseDown(number: Self.mouseEventNumber(event), at: event.timestamp)
            }
        }
        closePopover()
    }

    // MARK: - Dismissal monitors

    private func startMonitors() {
        stopMonitors()
        // Global monitors run on the main thread. Decide before the action
        // on mouse-up, using the event's location rather than the racing pointer.
        clickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown],
        ) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, self.popover.isShown else { return }
                let location = event.window?.convertPoint(toScreen: event.locationInWindow) ?? event.locationInWindow
                if event.type == .leftMouseDown {
                    guard !PopoverClickGuard.hitsButton(location, frame: self.buttonScreenFrame) else { return }
                    self.clickGuard.recordMouseDown(number: Self.mouseEventNumber(event), at: event.timestamp)
                }
                self.closePopover()
            }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown],
        ) { [weak self] event in
            guard let self, popover.isShown else { return event }
            if event.type == .keyDown {
                // Only consume ESCs addressed to this popover, not Settings.
                guard event.keyCode == UInt16(kVK_Escape),
                      let window = popover.contentViewController?.view.window, event.window === window
                else { return event }
                closePopover()
                return nil
            }
            // Global monitors miss clicks in this app. Do not treat popover
            // menus or helper windows as outside clicks.
            if SettingsWindowController.shared.owns(event.window) {
                closePopover()
            }
            return event
        }
    }

    private func stopMonitors() {
        if let clickMonitor {
            NSEvent.removeMonitor(clickMonitor)
            self.clickMonitor = nil
        }
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
            self.localMonitor = nil
        }
    }
}

struct StatusItemReading {
    let image: NSImage
    let description: String

    @MainActor
    func apply(to button: NSStatusBarButton) {
        button.image = image
        button.imagePosition = .imageOnly
        button.title = ""
        button.toolTip = description
        button.setAccessibilityLabel(description)
    }
}

@MainActor
private final class PopoverViewport: ObservableObject {
    @Published var heightBudget = PanelMetrics.maximumHeight
}

private struct StatusPopoverRoot<Content: View>: View {
    @ObservedObject var viewport: PopoverViewport
    let content: Content
    let onColorSchemeChange: (ColorScheme) -> Void

    var body: some View {
        content
            .environment(\.panelHeightBudget, viewport.heightBudget)
            .modifier(ThemedAppearance(onColorSchemeChange: onColorSchemeChange))
    }
}

enum ShortcutPopoverAnchor {
    static func canUseButton(_ button: CGRect, on screen: CGRect, visible: CGRect, topAreas: [CGRect]) -> Bool {
        guard !button.isEmpty, screen.insetBy(dx: -1, dy: -1).contains(button),
              visible.maxY < screen.maxY - 1, button.minY >= visible.maxY - 2
        else { return false }
        // On a notched screen the button must not overlap the cutout.
        return topAreas.isEmpty || topAreas.contains { $0.insetBy(dx: -1, dy: -1).contains(button) }
    }

    static func frame(in visible: CGRect, safeTop: CGFloat) -> CGRect {
        let top = min(visible.maxY, safeTop)
        return CGRect(x: floor(visible.midX), y: max(visible.minY, floor(top) - 4), width: 1, height: 1)
    }
}

/// Protect the button's own click and, if geometry was unavailable, only
/// suppress the matching release. Never use a debounce that eats a new click.
struct PopoverClickGuard {
    private var closingClick: (number: Int64, at: TimeInterval)?

    static func hitsButton(_ point: CGPoint, frame: CGRect?) -> Bool {
        guard let frame, !frame.isEmpty else { return false }
        return point.x >= frame.minX && point.x <= frame.maxX && point.y >= frame.minY && point.y <= frame.maxY
    }

    mutating func recordMouseDown(number: Int64?, at time: TimeInterval) {
        closingClick = number.map { ($0, time) }
    }

    mutating func consumeMouseUp(number: Int64?, at time: TimeInterval) -> Bool {
        defer { closingClick = nil }
        guard let closingClick, number == closingClick.number else { return false }
        return (0 ... 0.8).contains(time - closingClick.at)
    }
}
