import AppKit

/// Non-activating controls for a live scrolling capture. The target app keeps
/// keyboard focus while the user can stop with a useful output, save instead,
/// or discard the session.
@MainActor
final class ScrollingCaptureHUD: NSObject {
    enum Action {
        case copy
        case save
        case cancel
    }

    var onAction: ((Action) -> Void)?

    private let panel: NSPanel
    private let statusLabel = NSTextField(labelWithString: "正在准备滚动截图…")
    private var actionButtons: [NSButton] = []
    private var finishing = false

    init(screenFrame: NSRect) {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 64),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false,
        )
        super.init()

        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]

        let background = NSView()
        background.wantsLayer = true
        background.layer?.cornerRadius = 14
        background.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.82).cgColor

        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.startAnimation(nil)

        statusLabel.textColor = .white
        statusLabel.font = .systemFont(ofSize: 12, weight: .medium)
        statusLabel.lineBreakMode = .byTruncatingMiddle
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let copy = Self.button(title: "完成并复制", action: #selector(copyClicked), target: self)
        let save = Self.button(title: "保存", action: #selector(saveClicked), target: self)
        let cancel = Self.button(title: "取消", action: #selector(cancelClicked), target: self)
        actionButtons = [copy, save]

        let stack = NSStackView(views: [spinner, statusLabel, copy, save, cancel])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 14)
        background.addSubview(stack)
        stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            stack.topAnchor.constraint(equalTo: background.topAnchor),
            stack.bottomAnchor.constraint(equalTo: background.bottomAnchor),
        ])

        panel.contentView = background
        panel.setFrameOrigin(CGPoint(
            x: screenFrame.midX - panel.frame.width / 2,
            y: screenFrame.minY + 24,
        ))
        panel.orderFrontRegardless()
    }

    func update(frameCount: Int, totalHeight: Int) {
        guard !finishing else { return }
        setStatus("已捕获 \(frameCount) 帧 · 高 \(totalHeight) px")
    }

    func showAlignmentRetry() {
        guard !finishing else { return }
        setStatus("画面仍在变化，正在重新确认…")
    }

    func setFinishing() {
        guard !finishing else { return }
        finishing = true
        setStatus("正在完成长图…")
        actionButtons.forEach { $0.isEnabled = false }
    }

    private func setStatus(_ text: String) {
        statusLabel.stringValue = text
        statusLabel.toolTip = text
    }

    func close() {
        panel.orderOut(nil)
    }

    private static func button(title: String, action: Selector, target: AnyObject) -> NSButton {
        let button = NSButton(title: title, target: target, action: action)
        button.bezelStyle = .rounded
        button.controlSize = .small
        return button
    }

    @objc private func copyClicked() {
        onAction?(.copy)
    }

    @objc private func saveClicked() {
        onAction?(.save)
    }

    @objc private func cancelClicked() {
        onAction?(.cancel)
    }
}
