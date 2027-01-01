import AppKit
import UniformTypeIdentifiers

/// Preferences keep their native controls and use a fixed section rail
/// with a scrollable form for the selected category.
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate, NSTextFieldDelegate {
    static let shared = SettingsWindowController()
    static let minimumContentSize = NSSize(width: 660, height: 360)

    private typealias Theme = ShotTheme.Preferences
    private var window: NSWindow?
    private enum Page: Int, CaseIterable {
        case general, capture, storage, ocr, translation

        var title: String {
            switch self {
            case .general: "通用"
            case .capture: "截图"
            case .storage: "存储"
            case .ocr: "文字识别"
            case .translation: "翻译"
            }
        }

        var detail: String {
            switch self {
            case .general: "管理 AuraShot 的启动行为。"
            case .capture: "自定义全局快捷键和截图导出的外观。"
            case .storage: "管理保存目录、文件命名和保存方式。"
            case .ocr: "选择文字识别引擎，管理本地模型与服务。"
            case .translation: "选择离线模型，或配置 OpenAI 兼容服务。"
            }
        }

        var symbol: String {
            switch self {
            case .general: "gearshape"
            case .capture: "viewfinder"
            case .storage: "folder"
            case .ocr: "text.viewfinder"
            case .translation: "translate"
            }
        }
    }

    private enum ServiceStatus {
        case idle, running, starting, warning, failed

        var color: NSColor {
            switch self {
            case .idle: Theme.secondary
            case .running: Theme.success
            case .starting, .warning: Theme.warning
            case .failed: Theme.error
            }
        }

        var symbol: String {
            switch self {
            case .idle: "circle"
            case .running: "checkmark.circle.fill"
            case .starting: "clock"
            case .warning: "exclamationmark.triangle.fill"
            case .failed: "xmark.circle.fill"
            }
        }
    }

    private var currentPage = Page.capture
    private var pages: [Page: NSView] = [:]
    private var pageButtons: [Page: SettingsPageButton] = [:]
    private var pageHost: NSView?
    private var pageIcon: NSImageView?
    private var pageTitle: NSTextField?
    private var pageDetail: NSTextField?
    private var hotkeyRecorders: [(HotkeyRecorderView, () -> KeyCombo)] = []
    private var launchAtLoginSwitch: NSSwitch?
    private var pathLabel: NSTextField?
    private var autoSaveSwitch: NSSwitch?
    private var borderShadowSwitch: NSSwitch?
    private var patternField: NSTextField?
    private var patternPreview: NSTextField?
    private var ocrProviderPopup: NSPopUpButton?
    private var ocrEngineLabel: NSTextField?
    private var ocrModelLabel: NSTextField?
    private var ocrServerStatusLabel: NSTextField?
    private var ocrServerStatusIcon: NSImageView?
    private var ocrServerRestartButton: NSButton?
    private var isRestartingOcrServer = false
    private var translationProviderPopup: NSPopUpButton?
    private var translationModelLabel: NSTextField?
    private var translationAPIKeyField: NSSecureTextField?
    private var openAIBaseURLField: NSTextField?
    private var openAIModelField: NSTextField?
    private var hotkeyHintLabel: NSTextField?
    private var hotkeyHintIcon: NSImageView?

    func show() {
        if window == nil {
            buildWindow()
        }
        reloadValues()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - Window construction

    private func buildWindow() {
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 820, height: 588)
        let minSize = Self.minimumContentSize
        let style: NSWindow.StyleMask = [.titled, .closable, .resizable]
        let available = NSWindow.contentRect(forFrameRect: visible.insetBy(dx: 10, dy: 12), styleMask: style)
        let preferred = NSSize(width: max(minSize.width, min(800, available.width)),
                               height: max(minSize.height, min(532, available.height)))
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: preferred),
            styleMask: style,
            backing: .buffered,
            defer: false,
        )
        ShotTheme.configureWindow(window)
        window.title = "AuraShot 设置"
        window.contentMinSize = minSize
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentView = buildContent()
        self.window = window
        window.setFrameOrigin(NSPoint(x: visible.midX - window.frame.width / 2, y: visible.midY - window.frame.height / 2))
        window.recalculateKeyViewLoop()
    }

    func windowDidResignKey(_: Notification) {
        for (recorder, _) in hotkeyRecorders {
            recorder.cancelRecording()
        }
        // A global capture shortcut can take the window out of focus
        // without ending text editing. Commit what the live preview shows.
        if let draft = patternField?.currentEditor()?.string {
            commitFilenamePattern(draft)
        }
    }

    func windowDidBecomeKey(_: Notification) {
        if currentPage == .ocr {
            refreshOcrStatus()
        }
    }

    func buildContent() -> NSView {
        pages = [
            .general: makeGeneralPage(),
            .capture: makeCapturePage(),
            .storage: makeStoragePage(),
            .ocr: makeOcrPage(),
            .translation: makeTranslationPage(),
        ]
        let content = makeContent()
        displayPage(currentPage)
        return content
    }

    private func makeGeneralPage() -> NSView {
        // Read state from SMAppService so changes in System Settings stay in sync.
        let launch = makeSwitch("登录时启动", action: #selector(toggleLaunchAtLogin(_:)))
        launchAtLoginSwitch = launch
        return scrollableForm([
            section("应用启动", rows: [
                row("登录时启动", detail: label("登录 macOS 后自动在菜单栏运行。", color: Theme.secondary), control: launch),
            ]),
        ])
    }

    private func makeCapturePage() -> NSView {
        let settings = Settings.shared
        // Hotkey recorders. A combo equal to ANY other action's combo
        // would fail Carbon registration (or shadow it), so it's
        // rejected with an inline warning instead of being saved.
        let captureRecorder = HotkeyRecorderView(combo: settings.captureCombo)
        captureRecorder.onChange = { [weak self, weak captureRecorder] combo in
            if Settings.hotkeysConflict(combo, settings.ocrCombo)
                || Settings.hotkeysConflict(combo, settings.scrollingCombo)
            {
                NSSound.beep()
                captureRecorder?.combo = settings.captureCombo
                self?.showHotkeyConflict("截图快捷键与 OCR 或滚动截图快捷键相同")
                return
            }
            self?.showHotkeyConflict(nil)
            settings.captureCombo = combo
        }
        let ocrRecorder = HotkeyRecorderView(combo: settings.ocrCombo)
        ocrRecorder.onChange = { [weak self, weak ocrRecorder] combo in
            if Settings.hotkeysConflict(combo, settings.captureCombo)
                || Settings.hotkeysConflict(combo, settings.scrollingCombo)
            {
                NSSound.beep()
                ocrRecorder?.combo = settings.ocrCombo
                self?.showHotkeyConflict("OCR 快捷键与截图或滚动截图快捷键相同")
                return
            }
            self?.showHotkeyConflict(nil)
            settings.ocrCombo = combo
        }
        let scrollingRecorder = HotkeyRecorderView(combo: settings.scrollingCombo)
        scrollingRecorder.onChange = { [weak self, weak scrollingRecorder] combo in
            if Settings.hotkeysConflict(combo, settings.captureCombo)
                || Settings.hotkeysConflict(combo, settings.ocrCombo)
            {
                NSSound.beep()
                scrollingRecorder?.combo = settings.scrollingCombo
                self?.showHotkeyConflict("滚动截图快捷键与截图或 OCR 快捷键相同")
                return
            }
            self?.showHotkeyConflict(nil)
            settings.scrollingCombo = combo
        }

        captureRecorder.setAccessibilityLabel("截图快捷键")
        scrollingRecorder.setAccessibilityLabel("滚动截图快捷键")
        ocrRecorder.setAccessibilityLabel("OCR 快捷键")
        hotkeyRecorders = [
            (captureRecorder, { settings.captureCombo }),
            (scrollingRecorder, { settings.scrollingCombo }),
            (ocrRecorder, { settings.ocrCombo }),
        ]

        let hint = label("", font: ShotTheme.caption, color: Theme.secondary)
        let hintIcon = icon("keyboard", size: 12, tint: Theme.secondary)
        hintIcon.widthAnchor.constraint(equalToConstant: 16).isActive = true
        hotkeyHintLabel = hint
        hotkeyHintIcon = hintIcon
        showHotkeyConflict(nil)

        let borderShadow = makeSwitch("边框与阴影", action: #selector(toggleBorderShadow(_:)))
        borderShadowSwitch = borderShadow
        return scrollableForm([
            section("全局快捷键", rows: [
                row("区域截图", control: captureRecorder),
                row("滚动截图", control: scrollingRecorder),
                row("识别文字", control: ocrRecorder),
            ], footer: horizontal([hintIcon, hint], spacing: 6)),
            section("导出外观", rows: [
                row("边框与阴影", detail: label("为复制和保存的截图添加边框与阴影。", color: Theme.secondary), control: borderShadow),
            ]),
        ])
    }

    private func makeStoragePage() -> NSView {
        let path = valueLabel()
        pathLabel = path
        let choose = button("更改…", action: #selector(chooseFolder))
        choose.setAccessibilityLabel("更改保存位置")
        let autoSave = makeSwitch("自动保存", action: #selector(toggleAutoSave(_:)))
        autoSaveSwitch = autoSave

        let pattern = NSTextField(string: "")
        configureField(pattern, label: "文件名格式", action: #selector(patternChanged(_:)))
        pattern.placeholderString = Settings.defaultFilenamePattern
        pattern.cell?.sendsActionOnEndEditing = true
        pattern.delegate = self
        patternField = pattern
        let preview = valueLabel()
        patternPreview = preview

        return scrollableForm([
            section("保存方式", rows: [
                row("保存位置", detail: path, control: choose),
                row("自动保存", detail: label("直接写入上方目录，不再询问保存位置。", color: Theme.secondary), control: autoSave),
            ]),
            section("文件命名", rows: [
                row("文件名格式", control: pattern, stretchesControl: true),
                row("保存示例", control: preview, stretchesControl: true),
            ]),
        ])
    }

    private func makeOcrPage() -> NSView {
        let provider = popup("识别引擎", titles: OcrProvider.allCases.map(\.displayName), action: #selector(ocrProviderChanged(_:)))
        ocrProviderPopup = provider

        let engine = valueLabel()
        ocrEngineLabel = engine
        let chooseEngine = button("选择…", action: #selector(chooseOcrEngine))
        chooseEngine.setAccessibilityLabel("选择 OCR 引擎程序")
        let models = valueLabel()
        ocrModelLabel = models
        let chooseModels = button("选择…", action: #selector(chooseOcrModelDir))
        chooseModels.setAccessibilityLabel("选择 OCR 模型目录")

        let status = label("", font: ShotTheme.caption, color: Theme.secondary)
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        ocrServerStatusLabel = status
        let statusIcon = icon(ServiceStatus.idle.symbol, size: 11, tint: Theme.secondary)
        statusIcon.widthAnchor.constraint(equalToConstant: 14).isActive = true
        ocrServerStatusIcon = statusIcon
        let restart = button("重启", action: #selector(restartOcrServer))
        restart.setAccessibilityLabel("重启本地 OCR 服务")
        ocrServerRestartButton = restart

        return scrollableForm([
            section("识别方式", rows: [row("识别引擎", control: provider)]),
            section("PaddleOCR 本地配置", rows: [
                row("引擎程序", detail: engine, control: chooseEngine),
                row("模型目录", detail: models, control: chooseModels),
                row("服务状态", detail: horizontal([statusIcon, status], spacing: 6), control: restart),
            ]),
        ])
    }

    private func makeTranslationPage() -> NSView {
        let provider = popup("翻译后端", titles: TranslationProvider.allCases.map(\.displayName),
                             action: #selector(translationProviderChanged(_:)))
        translationProviderPopup = provider
        let model = valueLabel()
        translationModelLabel = model
        let chooseModel = button("选择…", action: #selector(chooseTranslationModel))
        chooseModel.setAccessibilityLabel("选择翻译模型文件")
        let automatic = button("自动选择", action: #selector(useAutomaticTranslationModel))
        automatic.toolTip = "自动优先使用已安装的 Hy-MT3-1.8B Q8_0"
        automatic.setAccessibilityLabel("自动选择翻译模型")

        let baseURL = NSTextField(string: "")
        configureField(baseURL, label: "API 地址", action: #selector(translationAPIConfigurationChanged(_:)))
        baseURL.cell?.sendsActionOnEndEditing = true
        baseURL.lineBreakMode = .byTruncatingMiddle
        openAIBaseURLField = baseURL
        let modelID = NSTextField(string: "")
        configureField(modelID, label: "模型名称", action: #selector(translationAPIConfigurationChanged(_:)))
        modelID.cell?.sendsActionOnEndEditing = true
        modelID.toolTip = "填写服务端接受的模型 ID"
        openAIModelField = modelID

        // Never display the saved secret in the field, even momentarily.
        let key = NSSecureTextField(string: "")
        configureField(key, label: "云端 API Key", action: #selector(saveTranslationAPIKey(_:)))
        translationAPIKeyField = key
        let saveKey = button("保存", action: #selector(saveTranslationAPIKey(_:)))
        saveKey.setAccessibilityLabel("保存 API Key")
        let clearKey = button("清除", action: #selector(clearTranslationAPIKey))
        clearKey.setAccessibilityLabel("清除已保存的 API Key")

        let privacy = horizontal([
            icon("lock", size: 11, tint: Theme.secondary),
            label("仅使用云端后端时发送识别文本，不发送截图。", font: ShotTheme.caption, color: Theme.secondary),
        ], spacing: 6)
        return scrollableForm([
            section("翻译方式", rows: [row("翻译后端", control: provider)]),
            section("本地模型", rows: [
                row("GGUF 模型", detail: model, control: horizontal([chooseModel, automatic], spacing: 6)),
            ]),
            section("云端连接", rows: [
                row("API 地址", control: baseURL, stretchesControl: true),
                row("模型名称", control: modelID, stretchesControl: true),
                row("API Key", control: horizontal([key, saveKey, clearKey], spacing: 6), stretchesControl: true),
            ], footer: privacy),
        ])
    }

    private func label(_ text: String, font: NSFont = ShotTheme.label, color: NSColor = Theme.ink) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = font
        label.textColor = color
        return label
    }

    private func icon(_ symbol: String, size: CGFloat, tint: NSColor) -> NSImageView {
        let view = NSImageView()
        view.image = ShotTheme.symbol(symbol, label: "", size: size)
        view.imageScaling = .scaleNone
        view.contentTintColor = tint
        view.setAccessibilityElement(false)
        return view
    }

    private func valueLabel() -> NSTextField {
        let value = label("", font: Theme.value, color: Theme.secondary)
        value.lineBreakMode = .byTruncatingMiddle
        value.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return value
    }

    private func button(_ title: String, action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.bezelStyle = .rounded
        button.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        return button
    }

    private func makeSwitch(_ title: String, action: Selector) -> NSSwitch {
        let control = NSSwitch()
        control.target = self
        control.action = action
        control.setAccessibilityLabel(title)
        return control
    }

    private func popup(_ title: String, titles: [String], action: Selector) -> NSPopUpButton {
        let control = NSPopUpButton(title: "", target: self, action: action)
        control.addItems(withTitles: titles)
        control.setAccessibilityLabel(title)
        return control
    }

    private func configureField(_ field: NSTextField, label: String, action: Selector) {
        field.font = Theme.value
        field.textColor = Theme.ink
        field.bezelStyle = .roundedBezel
        field.usesSingleLineMode = true
        field.target = self
        field.action = action
        field.setAccessibilityLabel(label)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    private func horizontal(_ views: [NSView], spacing: CGFloat) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.distribution = .fill
        stack.alignment = .centerY
        stack.spacing = spacing
        return stack
    }

    private func column(_ views: [NSView], spacing: CGFloat) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = spacing
        return stack
    }

    private func fillWidth(_ stack: NSStackView, with views: [NSView]) {
        for view in views {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
    }

    private func row(_ title: String, detail: NSView? = nil, control: NSView, stretchesControl: Bool = false) -> NSView {
        let name = label(title, font: Theme.rowTitle)
        let text = [name] + (detail.map { [$0] } ?? [])
        let copy = column(text, spacing: 4)
        // Let values compress before the row heading or native control does.
        fillWidth(copy, with: text)
        let row = SettingsFormRow()
        for view in [copy, control] {
            view.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(view)
        }
        let preferredHeight = row.heightAnchor.constraint(equalToConstant: 48)
        preferredHeight.priority = .defaultLow
        let inset = Theme.rowInset
        NSLayoutConstraint.activate([
            preferredHeight,
            row.heightAnchor.constraint(greaterThanOrEqualToConstant: 48),
            copy.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: inset),
            control.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -inset),
            copy.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            control.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            copy.topAnchor.constraint(greaterThanOrEqualTo: row.topAnchor, constant: 9),
            control.topAnchor.constraint(greaterThanOrEqualTo: row.topAnchor, constant: 7),
        ])
        if let toggle = control as? NSSwitch {
            row.linkLabel(copy, to: toggle)
        }
        if stretchesControl {
            copy.widthAnchor.constraint(equalToConstant: 96).isActive = true
        }
        // A detail gets the space left by the control, not just the width of its title above it.
        let spacing = if detail != nil || stretchesControl {
            control.leadingAnchor.constraint(equalTo: copy.trailingAnchor, constant: inset)
        } else {
            control.leadingAnchor.constraint(greaterThanOrEqualTo: copy.trailingAnchor, constant: inset)
        }
        spacing.isActive = true
        return row
    }

    private func section(_ title: String, rows: [NSView], footer: NSView? = nil) -> NSView {
        var items: [NSView] = []
        for row in rows {
            if !items.isEmpty {
                let rule = ShotSurfaceView(fill: Theme.hairline)
                rule.translatesAutoresizingMaskIntoConstraints = false
                rule.heightAnchor.constraint(equalToConstant: 1).isActive = true
                let insetRule = NSStackView(views: [rule])
                insetRule.edgeInsets = NSEdgeInsets(top: 0, left: Theme.rowInset, bottom: 0, right: Theme.rowInset)
                items.append(insetRule)
            }
            items.append(row)
        }
        let list = column(items, spacing: 0)
        fillWidth(list, with: items)
        let panel = ShotSurfaceView(fill: Theme.surface, radius: Theme.groupRadius, stroke: Theme.hairline)
        list.translatesAutoresizingMaskIntoConstraints = false
        panel.addSubview(list)
        NSLayoutConstraint.activate([
            list.topAnchor.constraint(equalTo: panel.topAnchor),
            list.bottomAnchor.constraint(equalTo: panel.bottomAnchor),
            list.leadingAnchor.constraint(equalTo: panel.leadingAnchor),
            list.trailingAnchor.constraint(equalTo: panel.trailingAnchor),
        ])

        let heading = label(title, font: ShotTheme.heading)
        if #available(macOS 26.0, *) {
            heading.setAccessibilityRole(.headingRole)
        }
        let stack = column([heading, panel] + (footer.map { [$0] } ?? []), spacing: 8)
        fillWidth(stack, with: [panel])
        if let footer {
            footer.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor).isActive = true
        }
        return stack
    }

    private func scrollableForm(_ sections: [NSView]) -> NSScrollView {
        let scroll = SettingsFormScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.verticalScrollElasticity = .none
        let document = SettingsFormDocument()
        document.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = document
        let form = column(sections, spacing: 20)
        fillWidth(form, with: sections)
        form.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(form)
        let inset = Theme.inset
        let fullWidth = form.widthAnchor.constraint(equalTo: document.widthAnchor, constant: -inset * 2)
        fullWidth.priority = .defaultHigh
        NSLayoutConstraint.activate([
            fullWidth,
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            form.topAnchor.constraint(equalTo: document.topAnchor, constant: 20),
            form.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: inset),
            form.trailingAnchor.constraint(lessThanOrEqualTo: document.trailingAnchor, constant: -inset),
            form.widthAnchor.constraint(lessThanOrEqualToConstant: 640),
            form.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -inset),
        ])
        return scroll
    }

    private func makeSidebar() -> NSView {
        let rail = ShotSurfaceView(fill: Theme.rail)
        let signature = NSStackView(views: [
            icon("camera.viewfinder", size: 17, tint: Theme.accent),
            label("AuraShot", font: ShotTheme.heading),
        ])
        signature.alignment = .centerY
        signature.spacing = 8

        let navigation = NSStackView()
        navigation.orientation = .vertical
        navigation.alignment = .leading
        navigation.spacing = 4
        for page in Page.allCases {
            let button = SettingsPageButton(title: page.title, target: self, action: #selector(selectPage(_:)))
            button.isBordered = false
            button.setButtonType(.momentaryChange)
            button.focusRingType = .exterior
            button.image = ShotTheme.symbol(page.symbol, label: page.title, size: 14)
            button.tag = page.rawValue
            button.setAccessibilityRole(.radioButton)
            button.setAccessibilityLabel(page.title)
            navigation.addArrangedSubview(button)
            button.widthAnchor.constraint(equalTo: navigation.widthAnchor).isActive = true
            button.heightAnchor.constraint(equalToConstant: 34).isActive = true
            if page == .storage {
                navigation.setCustomSpacing(12, after: button)
            }
            pageButtons[page] = button
        }
        for view in [signature, navigation] {
            view.translatesAutoresizingMaskIntoConstraints = false
            rail.addSubview(view)
        }
        NSLayoutConstraint.activate([
            signature.topAnchor.constraint(equalTo: rail.topAnchor, constant: 28),
            signature.leadingAnchor.constraint(equalTo: rail.leadingAnchor, constant: 19),
            navigation.topAnchor.constraint(equalTo: signature.bottomAnchor, constant: 22),
            navigation.leadingAnchor.constraint(equalTo: rail.leadingAnchor, constant: 12),
            navigation.trailingAnchor.constraint(equalTo: rail.trailingAnchor, constant: -12),
        ])
        return rail
    }

    private func makeHeader() -> NSView {
        let plate = ShotSurfaceView(fill: Theme.selection, radius: 9, stroke: Theme.selectionEdge)
        let glyph = icon(currentPage.symbol, size: 18, tint: Theme.accent)
        glyph.translatesAutoresizingMaskIntoConstraints = false
        plate.addSubview(glyph)
        NSLayoutConstraint.activate([
            plate.widthAnchor.constraint(equalToConstant: 42),
            plate.heightAnchor.constraint(equalToConstant: 42),
            glyph.centerXAnchor.constraint(equalTo: plate.centerXAnchor),
            glyph.centerYAnchor.constraint(equalTo: plate.centerYAnchor),
        ])
        pageIcon = glyph

        let title = label("", font: Theme.title)
        if #available(macOS 26.0, *) {
            title.setAccessibilityRole(.headingRole)
        }
        pageTitle = title
        let detail = label("", color: Theme.secondary)
        pageDetail = detail
        let copy = column([title, detail], spacing: 4)
        return horizontal([plate, copy], spacing: 13)
    }

    private func makeContent() -> NSView {
        let content = ShotSurfaceView(fill: Theme.canvas)
        let rail = makeSidebar()
        let rule = ShotSurfaceView(fill: Theme.hairline)
        let separator = ShotSurfaceView(fill: Theme.hairline)
        let header = makeHeader()
        let host = NSView()
        pageHost = host

        for view in [rail, rule, header, separator, host] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            rail.topAnchor.constraint(equalTo: content.topAnchor),
            rail.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            rail.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            rail.widthAnchor.constraint(equalToConstant: Theme.sidebarWidth),
            rule.topAnchor.constraint(equalTo: content.topAnchor),
            rule.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            rule.leadingAnchor.constraint(equalTo: rail.trailingAnchor),
            rule.widthAnchor.constraint(equalToConstant: 1),
            header.topAnchor.constraint(equalTo: content.topAnchor, constant: 21),
            header.leadingAnchor.constraint(equalTo: rule.trailingAnchor, constant: Theme.inset),
            header.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -Theme.inset),
            separator.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 19),
            separator.leadingAnchor.constraint(equalTo: rule.trailingAnchor),
            separator.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            separator.heightAnchor.constraint(equalToConstant: 1),
            host.topAnchor.constraint(equalTo: separator.bottomAnchor),
            host.leadingAnchor.constraint(equalTo: rule.trailingAnchor),
            host.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            host.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        return content
    }

    @objc private func selectPage(_ sender: NSButton) {
        guard let page = Page(rawValue: sender.tag), page != currentPage else { return }
        // Commit any edits and let the shortcut recorder resume its hotkeys.
        if let window, window.firstResponder !== sender, !window.makeFirstResponder(nil) {
            return
        }
        displayPage(page)
        if page == .ocr, window != nil {
            refreshOcrStatus()
        }
    }

    private func displayPage(_ page: Page) {
        guard let host = pageHost, let view = pages[page] else { return }
        currentPage = page
        pageIcon?.image = ShotTheme.symbol(page.symbol, label: "", size: 18)
        pageTitle?.stringValue = page.title
        pageDetail?.stringValue = page.detail
        for (item, button) in pageButtons {
            button.isCurrent = item == page
        }
        host.subviews.forEach { $0.removeFromSuperview() }
        view.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: host.topAnchor),
            view.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            view.bottomAnchor.constraint(equalTo: host.bottomAnchor),
        ])
        window?.recalculateKeyViewLoop()
    }

    // MARK: - Values

    private func reloadValues() {
        let settings = Settings.shared
        for (recorder, combo) in hotkeyRecorders {
            recorder.combo = combo()
        }
        launchAtLoginSwitch?.state = LaunchAtLogin.isEnabled ? .on : .off
        pathLabel?.stringValue = (settings.saveDirectory.path as NSString).abbreviatingWithTildeInPath
        pathLabel?.toolTip = settings.saveDirectory.path
        autoSaveSwitch?.state = settings.autoSave ? .on : .off
        borderShadowSwitch?.state = settings.borderShadow ? .on : .off
        patternField?.stringValue = settings.filenamePattern
        ocrProviderPopup?.selectItem(at: OcrProvider.allCases.firstIndex(of: settings.ocrProvider) ?? 0)
        translationProviderPopup?.selectItem(
            at: TranslationProvider.allCases.firstIndex(of: settings.translationProvider) ?? 0,
        )
        updateTranslationModelLabel()
        showTranslationAPIAddress(settings.openAIBaseURL)
        openAIModelField?.stringValue = settings.openAIModel
        translationAPIKeyField?.stringValue = ""
        translationAPIKeyField?.placeholderString = TranslationAPIKeyStore.load() == nil
            ? "输入 API Key" : "已保存（输入以替换）"
        updatePatternPreview(settings.filenamePattern)
        refreshOcrStatus()
    }

    private func refreshOcrStatus() {
        updateOcrStatus()
        Task { [weak self] in
            await MllmServerClient.shared.refresh()
            self?.updateOcrStatus()
        }
    }

    /// Keep the OCR paths and the service's text, icon and tone in sync.
    private func updateOcrStatus() {
        let settings = Settings.shared
        let configuredEngine = settings.ocrEnginePath
        let resolvedEngine = MllmOcrEngine.resolveServer()
        ocrEngineLabel?.stringValue = configuredEngine.isEmpty
            ? "自动选择 mllm_server"
            : (configuredEngine as NSString).abbreviatingWithTildeInPath
        ocrEngineLabel?.toolTip = configuredEngine.isEmpty ? (resolvedEngine ?? "未找到 mllm_server") : configuredEngine
        let modelDirectory = settings.ocrModelDir.path
        ocrModelLabel?.stringValue = (modelDirectory as NSString).abbreviatingWithTildeInPath
        ocrModelLabel?.toolTip = modelDirectory

        // Static resolvability check, shown when nothing is running yet.
        var standbyIssue: String?
        do {
            _ = try MllmOcrEngine.resolveModels()
            if resolvedEngine == nil {
                _ = try MllmOcrEngine.resolveCLI()
                standbyIssue = "未找到 mllm_server，回退一次性 CLI（每次识别较慢）"
            }
        } catch {
            standbyIssue = error.localizedDescription
        }

        let status = MllmServerClient.shared.status
        let external = status.healthyExternal && (status.phase == .stopped || status.phase == .failed)
        let port = MllmServerClient.shared.baseURL.port.map { " · 端口 \($0)" } ?? ""
        ocrServerRestartButton?.isEnabled = !isRestartingOcrServer && !external
        ocrServerRestartButton?.toolTip = external ? "重启仅适用于 AuraShot 启动的服务" : nil
        if external {
            setOcrStatus("外部服务运行中\(port) · 请在外部重启", state: .running)
            return
        }
        switch status.phase {
        case .running:
            setOcrStatus("运行中 · 本应用\(port)", state: .running)
        case .booting:
            setOcrStatus("启动中 · 正在加载模型…", state: .starting)
        case .failed:
            setOcrStatus("启动失败：\(status.detail)", state: .failed)
        case .stopped:
            if let standbyIssue {
                setOcrStatus(standbyIssue, state: .warning)
            } else if status.detail.isEmpty {
                setOcrStatus("就绪 · 首次识别时启动", state: .idle)
            } else {
                setOcrStatus("未运行：\(status.detail)", state: .warning)
            }
        }
    }

    private func setOcrStatus(_ text: String, state: ServiceStatus) {
        ocrServerStatusLabel?.stringValue = text
        ocrServerStatusLabel?.textColor = state.color
        ocrServerStatusLabel?.toolTip = text
        ocrServerStatusIcon?.image = ShotTheme.symbol(state.symbol, label: "", size: 11)
        ocrServerStatusIcon?.contentTintColor = state.color
    }

    private func showHotkeyConflict(_ message: String?) {
        let color = message == nil ? Theme.secondary : Theme.error
        hotkeyHintLabel?.stringValue = message ?? "点按快捷键开始录制，按 Esc 取消。"
        hotkeyHintLabel?.textColor = color
        hotkeyHintIcon?.image = ShotTheme.symbol(message == nil ? "keyboard" : "exclamationmark.circle", label: "", size: 12)
        hotkeyHintIcon?.contentTintColor = color
    }

    func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSTextField, field === patternField else { return }
        updatePatternPreview(field.currentEditor()?.string ?? field.stringValue)
    }

    private func updatePatternPreview(_ value: String) {
        let pattern = value.trimmingCharacters(in: .whitespaces)
        let example = Settings.renderFileName(pattern: pattern.isEmpty ? Settings.defaultFilenamePattern : pattern)
        patternPreview?.stringValue = example
        patternPreview?.toolTip = example
    }

    // MARK: - Actions

    @objc private func chooseFolder() {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.directoryURL = Settings.shared.saveDirectory
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Settings.shared.saveDirectory = url
            self?.pathLabel?.stringValue = (url.path as NSString).abbreviatingWithTildeInPath
            self?.pathLabel?.toolTip = url.path
        }
    }

    @objc private func toggleLaunchAtLogin(_ sender: NSSwitch) {
        do {
            try LaunchAtLogin.setEnabled(sender.state == .on)
        } catch {
            // Roll the switch back so it never claims a state the
            // system didn't accept (e.g. disallowed by a profile).
            sender.state = LaunchAtLogin.isEnabled ? .on : .off
            let alert = NSAlert()
            alert.messageText = "开机启动设置失败"
            alert.informativeText = error.localizedDescription
            alert.alertStyle = .warning
            if let window {
                alert.beginSheetModal(for: window)
            } else {
                alert.runModal()
            }
        }
    }

    @objc private func toggleAutoSave(_ sender: NSSwitch) {
        Settings.shared.autoSave = (sender.state == .on)
    }

    @objc private func toggleBorderShadow(_ sender: NSSwitch) {
        Settings.shared.borderShadow = (sender.state == .on)
    }

    @objc private func ocrProviderChanged(_ sender: NSPopUpButton) {
        guard OcrProvider.allCases.indices.contains(sender.indexOfSelectedItem) else { return }
        Settings.shared.ocrProvider = OcrProvider.allCases[sender.indexOfSelectedItem]
    }

    @objc private func chooseOcrEngine() {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = false
        panel.directoryURL = URL(fileURLWithPath: NSHomeDirectory())
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Settings.shared.ocrEnginePath = url.path
            self?.updateOcrStatus()
        }
    }

    @objc private func restartOcrServer() {
        guard ocrServerRestartButton?.isEnabled == true else { return }
        guard let binary = MllmOcrEngine.resolveServer() else {
            setOcrStatus("未找到 mllm_server 二进制", state: .warning)
            return
        }
        let model: String
        let mmproj: String
        do {
            (model, mmproj) = try MllmOcrEngine.resolveModels()
        } catch {
            setOcrStatus(error.localizedDescription, state: .warning)
            return
        }
        isRestartingOcrServer = true
        ocrServerRestartButton?.isEnabled = false
        setOcrStatus("启动中 · 正在加载模型…", state: .starting)
        Task { [weak self] in
            _ = await MllmServerClient.shared.restart(binary: binary, model: model, mmproj: mmproj)
            self?.isRestartingOcrServer = false
            self?.updateOcrStatus()
        }
    }

    @objc private func chooseOcrModelDir() {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = Settings.shared.ocrModelDir
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Settings.shared.ocrModelDir = url
            self?.updateOcrStatus()
        }
    }

    @objc private func translationProviderChanged(_ sender: NSPopUpButton) {
        guard TranslationProvider.allCases.indices.contains(sender.indexOfSelectedItem) else { return }
        Settings.shared.translationProvider = TranslationProvider.allCases[sender.indexOfSelectedItem]
    }

    @objc private func chooseTranslationModel() {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [UTType(filenameExtension: "gguf") ?? .data]
        panel.directoryURL = (try? MllmTranslationEngine.resolveModel()).map {
            URL(fileURLWithPath: $0).deletingLastPathComponent()
        } ?? FileManager.default.homeDirectoryForCurrentUser
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            MllmTranslationEngine.shared.cancelPrewarm()
            Settings.shared.translationModelPath = url.path
            self?.updateTranslationModelLabel()
        }
    }

    @objc private func useAutomaticTranslationModel() {
        MllmTranslationEngine.shared.cancelPrewarm()
        Settings.shared.translationModelPath = ""
        updateTranslationModelLabel()
    }

    private func updateTranslationModelLabel() {
        let configured = Settings.shared.translationModelPath
        let path = configured.isEmpty ? (try? MllmTranslationEngine.resolveModel()) : configured
        if let path {
            let model = URL(fileURLWithPath: path).lastPathComponent
            translationModelLabel?.stringValue = configured.isEmpty ? "自动：\(model)" : model
            translationModelLabel?.toolTip = path
        } else {
            translationModelLabel?.stringValue = "未找到 Hy-MT3 或 Qwen 模型"
            translationModelLabel?.toolTip = "请选择本地 GGUF 模型文件"
        }
    }

    @objc private func saveTranslationAPIKey(_: NSControl) {
        let key = translationAPIKeyField?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // The secure field is intentionally empty after a successful save.
        // An empty action (Return/focus loss) must not erase the stored secret;
        // deletion is owned exclusively by the explicit Clear button.
        guard !key.isEmpty else { return }
        do {
            try TranslationAPIKeyStore.save(key)
            translationAPIKeyField?.stringValue = ""
            translationAPIKeyField?.placeholderString = "已保存（输入以替换）"
        } catch {
            showError(error)
        }
    }

    @objc private func clearTranslationAPIKey() {
        do {
            try TranslationAPIKeyStore.save("")
            translationAPIKeyField?.stringValue = ""
            translationAPIKeyField?.placeholderString = "输入 API Key"
        } catch {
            showError(error)
        }
    }

    private func showTranslationAPIAddress(_ address: String) {
        openAIBaseURLField?.stringValue = address
        openAIBaseURLField?.toolTip = "\(address)\n支持服务根地址、/v1 或完整 /chat/completions 地址"
    }

    @objc private func translationAPIConfigurationChanged(_ sender: NSTextField) {
        let settings = Settings.shared
        let value = sender.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if sender === openAIBaseURLField {
            // An empty draft must not silently send future requests to another host.
            if !value.isEmpty {
                settings.openAIBaseURL = value
            }
            showTranslationAPIAddress(settings.openAIBaseURL)
        } else if sender === openAIModelField {
            if !value.isEmpty {
                settings.openAIModel = value
            }
            sender.stringValue = settings.openAIModel
        }
    }

    private func showError(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = "翻译设置保存失败"
        alert.informativeText = error.localizedDescription
        alert.alertStyle = .warning
        if let window {
            alert.beginSheetModal(for: window)
        }
    }

    @objc private func patternChanged(_ sender: NSTextField) {
        commitFilenamePattern(sender.stringValue)
    }

    private func commitFilenamePattern(_ draft: String) {
        let value = draft.trimmingCharacters(in: .whitespaces)
        Settings.shared.filenamePattern = value.isEmpty ? Settings.defaultFilenamePattern : value
        updatePatternPreview(value)
    }
}

private final class SettingsFormRow: NSView {
    private weak var linkedSwitch: NSSwitch?

    func linkLabel(_ label: NSView, to control: NSSwitch) {
        linkedSwitch = control
        label.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(toggleFromLabel)))
    }

    @objc private func toggleFromLabel() {
        guard let control = linkedSwitch, control.isEnabled else { return }
        control.state = control.state == .on ? .off : .on
        control.sendAction(control.action, to: control.target)
    }
}

private final class SettingsFormScrollView: NSScrollView {
    private var isRelayoutingDocument = false

    override func tile() {
        let widthBefore = contentView.frame.width
        super.tile()
        // Under legacy scrollbars (e.g. external mouse or headless macOS CI),
        // tile() can unhide the vertical scroller and shrink contentView after
        // Auto Layout has already sized documentView. Converge document width
        // immediately so it does not overflow horizontally by the scroller width.
        guard !isRelayoutingDocument, documentView != nil,
              abs(contentView.frame.width - widthBefore) > 0.5
        else { return }
        isRelayoutingDocument = true
        defer { isRelayoutingDocument = false }
        contentView.layoutSubtreeIfNeeded()
    }
}

private final class SettingsFormDocument: NSView {
    override var isFlipped: Bool {
        true
    }
}

private final class SettingsPageButton: NSButton {
    private typealias Theme = ShotTheme.Preferences
    private var hoverArea: NSTrackingArea?
    private var isHovered = false {
        didSet { needsDisplay = true }
    }

    var isCurrent = false {
        didSet {
            setAccessibilityValue(NSNumber(value: isCurrent))
            needsDisplay = true
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea {
            removeTrackingArea(hoverArea)
        }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeAlways],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with _: NSEvent) {
        isHovered = true
    }

    override func mouseExited(with _: NSEvent) {
        isHovered = false
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override var focusRingMaskBounds: NSRect {
        bounds
    }

    override func drawFocusRingMask() {
        bezel.fill()
    }

    private var bezel: NSBezierPath {
        let radius = Theme.controlRadius
        return NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
    }

    override func draw(_: NSRect) {
        if isCurrent || isHighlighted || isHovered {
            let path = bezel
            (isCurrent || isHighlighted ? Theme.selection : Theme.hover).setFill()
            path.fill()
            if isCurrent {
                Theme.selectionEdge.setStroke()
                path.lineWidth = 1
                path.stroke()
                Theme.accent.setFill()
                let marker = NSRect(x: bounds.minX + 5, y: bounds.midY - 5, width: 2, height: 10)
                NSBezierPath(roundedRect: marker, xRadius: 1, yRadius: 1).fill()
            }
        }
        let ink = isCurrent ? Theme.accent : Theme.secondary
        if let glyph = image?.withSymbolConfiguration(.init(paletteColors: [ink])) {
            glyph.isTemplate = false
            glyph.draw(at: NSPoint(x: 23 - glyph.size.width / 2, y: bounds.midY - glyph.size.height / 2),
                       from: .zero, operation: .sourceOver, fraction: 1)
        }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: isCurrent ? ShotTheme.action : ShotTheme.label,
            .foregroundColor: Theme.ink,
        ]
        let height = title.size(withAttributes: attrs).height
        title.draw(at: NSPoint(x: 40, y: bounds.midY - height / 2), withAttributes: attrs)
    }
}
