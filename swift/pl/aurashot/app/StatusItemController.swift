import AppKit

/// The native status menu mirrors the global shortcuts without registering
/// a second set of key equivalents in AppKit.
@MainActor
final class StatusItemController: NSObject {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let onCapture: () -> Void
    private let onOCR: () -> Void
    private let onScrollingCapture: () -> Void
    private let onPinClipboard: () -> Void
    private let onSettings: () -> Void
    private let onRetryHotkeys: () -> Void

    private var captureItem: NSMenuItem?
    private var ocrItem: NSMenuItem?
    private var scrollingItem: NSMenuItem?
    private var hotkeyWarningItem: NSMenuItem?

    init(
        onCapture: @escaping () -> Void,
        onOCR: @escaping () -> Void,
        onScrollingCapture: @escaping () -> Void,
        onPinClipboard: @escaping () -> Void,
        onSettings: @escaping () -> Void,
        onRetryHotkeys: @escaping () -> Void,
    ) {
        self.onCapture = onCapture
        self.onOCR = onOCR
        self.onScrollingCapture = onScrollingCapture
        self.onPinClipboard = onPinClipboard
        self.onSettings = onSettings
        self.onRetryHotkeys = onRetryHotkeys
        super.init()

        // Preserve the user’s system-managed menu-bar position and visibility.
        statusItem.autosaveName = "AuraShot"
        statusItem.button?.image = ShotTheme.symbol("camera.viewfinder", label: "AuraShot", size: 17)

        let menu = NSMenu(title: "AuraShot")
        menu.appearance = ShotTheme.appearance
        menu.addItem(.sectionHeader(title: "AuraShot"))
        let warning = makeItem("快捷键被占用，点此重试", symbol: "exclamationmark.triangle", action: #selector(retryHotkeysClicked))
        warning.isHidden = true
        menu.addItem(warning)
        hotkeyWarningItem = warning

        let capture = makeItem("区域截图", symbol: "viewfinder", action: #selector(captureClicked))
        let scrolling = makeItem("滚动截图", symbol: "rectangle.expand.vertical", action: #selector(scrollingClicked))
        let ocr = makeItem("截图并识别文字", symbol: "text.viewfinder", action: #selector(ocrClicked))
        captureItem = capture
        scrollingItem = scrolling
        ocrItem = ocr
        for item in [capture, scrolling, ocr] {
            menu.addItem(item)
        }

        menu.addItem(.separator())
        menu.addItem(makeItem("贴出剪贴板图片", symbol: "pin", action: #selector(pinClicked)))
        menu.addItem(makeItem("打开截图目录", symbol: "folder", action: #selector(revealClicked)))
        menu.addItem(.separator())
        menu.addItem(makeItem("偏好设置…", symbol: "gearshape", action: #selector(settingsClicked), key: ","))
        menu.addItem(makeItem("退出 AuraShot", symbol: "power", action: #selector(quitClicked), key: "q"))
        statusItem.menu = menu

        refreshShortcutTitles()
    }

    private func makeItem(_ title: String, symbol: String, action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.image = ShotTheme.symbol(symbol, label: title, size: 13)
        item.target = self
        return item
    }

    func refreshShortcutTitles() {
        updateShortcut(captureItem, title: "区域截图", combo: Settings.shared.captureCombo)
        updateShortcut(scrollingItem, title: "滚动截图", combo: Settings.shared.scrollingCombo)
        updateShortcut(ocrItem, title: "截图并识别文字", combo: Settings.shared.ocrCombo)
    }

    private func updateShortcut(_ item: NSMenuItem?, title: String, combo: KeyCombo) {
        // Carbon owns the binding. Keep the shortcut as a visible readout
        // so the native menu does not dispatch it again while AuraShot is key.
        item?.title = "\(title)　\(combo.display)"
        let label = NSMutableAttributedString(string: "\(title)　")
        label.append(NSAttributedString(string: combo.display, attributes: [.font: ShotTheme.readout]))
        item?.attributedTitle = label
    }

    func setHotkeyWarningVisible(_ visible: Bool) {
        hotkeyWarningItem?.isHidden = !visible
    }

    @objc private func captureClicked() {
        onCapture()
    }

    @objc private func settingsClicked() {
        onSettings()
    }

    @objc private func ocrClicked() {
        onOCR()
    }

    @objc private func scrollingClicked() {
        onScrollingCapture()
    }

    @objc private func pinClicked() {
        onPinClipboard()
    }

    @objc private func revealClicked() {
        let directory = Settings.shared.saveDirectory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(directory)
    }

    @objc private func retryHotkeysClicked() {
        onRetryHotkeys()
    }

    @objc private func quitClicked() {
        NSApp.terminate(nil)
    }
}
