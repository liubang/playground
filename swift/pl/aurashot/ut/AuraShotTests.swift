import AppKit
@testable import AuraShot
import XCTest

/// Pure-geometry tests: the crop math from design doc §6.2 (outward
/// rounding, y-flip, image-bounds clamping) without needing NSScreen.
final class CropGeometryTests: XCTestCase {
    func testOutwardRoundingOnFractionalSelection() {
        let crop = DisplayContext.cropRectPixels(
            selectionPoints: CGRect(x: 10.3, y: 20.6, width: 100.2, height: 50.4),
            scale: 2,
            imageWidth: 2000,
            imageHeight: 1000,
        )
        // x0 = floor(20.6) = 20, x1 = ceil(221.0) = 221 → width 201
        // y0 = floor(41.2) = 41, y1 = ceil(142.0) = 142 → height 101,
        // and the y axis flips: cropY = imageHeight - y1.
        XCTAssertEqual(crop, CGRect(x: 20, y: 858, width: 201, height: 101))
    }

    func testCropClampedToImageBounds() {
        let crop = DisplayContext.cropRectPixels(
            selectionPoints: CGRect(x: -50, y: -50, width: 200, height: 200),
            scale: 1,
            imageWidth: 500,
            imageHeight: 500,
        )
        // y0 = -50, y1 = 150 → cropY = 500 - 150 = 350; x clamped at 0.
        XCTAssertEqual(crop, CGRect(x: 0, y: 350, width: 150, height: 150))
    }

    func testIntegralSelectionIsExact() {
        let crop = DisplayContext.cropRectPixels(
            selectionPoints: CGRect(x: 100, y: 100, width: 200, height: 150),
            scale: 2,
            imageWidth: 4000,
            imageHeight: 3000,
        )
        XCTAssertEqual(crop, CGRect(x: 200, y: 2500, width: 400, height: 300))
    }
}

/// Annotations must ride along when the selection moves or resizes.
final class AnnotationTransformTests: XCTestCase {
    func testTranslated() {
        let annotation = Annotation(
            tool: .rectangle,
            start: CGPoint(x: 10, y: 10),
            end: CGPoint(x: 110, y: 60),
        )
        let moved = annotation.translated(by: CGPoint(x: 5, y: -8))
        XCTAssertEqual(moved.start, CGPoint(x: 15, y: 2))
        XCTAssertEqual(moved.end, CGPoint(x: 115, y: 52))
    }

    func testTranslatedFreehandMovesEveryPoint() {
        var annotation = Annotation(tool: .freehand, start: .zero, end: .zero)
        annotation.points = [CGPoint(x: 1, y: 1), CGPoint(x: 5, y: 9)]
        let moved = annotation.translated(by: CGPoint(x: 10, y: 10))
        XCTAssertEqual(moved.points, [CGPoint(x: 11, y: 11), CGPoint(x: 15, y: 19)])
    }

    func testMappedScalesIntoNewRect() {
        let annotation = Annotation(
            tool: .rectangle,
            start: CGPoint(x: 100, y: 100),
            end: CGPoint(x: 200, y: 200),
        )
        // Source rect doubles in size and shifts right by 100.
        let mapped = annotation.mapped(
            from: CGRect(x: 100, y: 100, width: 100, height: 100),
            to: CGRect(x: 200, y: 100, width: 200, height: 200),
        )
        XCTAssertEqual(mapped.start, CGPoint(x: 200, y: 100))
        XCTAssertEqual(mapped.end, CGPoint(x: 400, y: 300))
    }

    func testMappedWithDegenerateSourceIsIdentity() {
        let annotation = Annotation(
            tool: .arrow,
            start: CGPoint(x: 1, y: 2),
            end: CGPoint(x: 3, y: 4),
        )
        let mapped = annotation.mapped(from: .zero, to: CGRect(x: 0, y: 0, width: 10, height: 10))
        XCTAssertEqual(mapped.start, annotation.start)
        XCTAssertEqual(mapped.end, annotation.end)
    }

    func testMosaicScaleRoundTripsThroughTransforms() {
        var annotation = Annotation(tool: .mosaic, start: .zero, end: CGPoint(x: 10, y: 10))
        annotation.mosaicScale = 1.5
        let moved = annotation.translated(by: CGPoint(x: 1, y: 1))
            .mapped(from: CGRect(x: 0, y: 0, width: 100, height: 100),
                    to: CGRect(x: 0, y: 0, width: 200, height: 200))
        XCTAssertEqual(moved.mosaicScale, 1.5)
    }
}

final class KeyComboTests: XCTestCase {
    func testDisplayStringOrdersModifiers() {
        let display = KeyCombo.displayString(
            carbonModifiers: Carbon.Modifier.cmd | Carbon.Modifier.shift,
            keyCharacter: "x",
        )
        XCTAssertEqual(display, "⇧⌘X")
    }

    func testDisplayStringFullModifierSet() {
        let display = KeyCombo.displayString(
            carbonModifiers: Carbon.Modifier.control | Carbon.Modifier.option
                | Carbon.Modifier.shift | Carbon.Modifier.cmd,
            keyCharacter: "p",
        )
        XCTAssertEqual(display, "⌃⌥⇧⌘P")
    }

    func testHotkeyConflictRequiresSameKeyAndModifiers() {
        let a = KeyCombo(keyCode: 7, carbonModifiers: Carbon.Modifier.cmd, display: "")
        let same = KeyCombo(keyCode: 7, carbonModifiers: Carbon.Modifier.cmd, display: "different")
        let otherKey = KeyCombo(keyCode: 8, carbonModifiers: Carbon.Modifier.cmd, display: "")
        let otherMods = KeyCombo(keyCode: 7, carbonModifiers: Carbon.Modifier.cmd | Carbon.Modifier.shift, display: "")
        XCTAssertTrue(Settings.hotkeysConflict(a, same))
        XCTAssertFalse(Settings.hotkeysConflict(a, otherKey))
        XCTAssertFalse(Settings.hotkeysConflict(a, otherMods))
    }
}

final class ShotThemeTests: XCTestCase {
    func testDarkHardPaletteDoesNotFollowTheDrawingAppearance() async throws {
        try await MainActor.run {
            let palette: [(NSColor, UInt32)] = [
                (ShotTheme.Window.canvas, 0x1E2326),
                (ShotTheme.Window.surface, 0x272E33),
                (ShotTheme.Window.ink, 0xD3C6AA),
                (ShotTheme.accent, 0x7FBBB3),
            ]
            for name in [NSAppearance.Name.aqua, .darkAqua] {
                let appearance = try XCTUnwrap(NSAppearance(named: name))
                appearance.performAsCurrentDrawingAppearance {
                    for (color, rgb) in palette {
                        let expected = NSColor(
                            srgbRed: CGFloat((rgb >> 16) & 0xFF) / 255,
                            green: CGFloat((rgb >> 8) & 0xFF) / 255,
                            blue: CGFloat(rgb & 0xFF) / 255,
                            alpha: 1,
                        )
                        XCTAssertEqual(color.usingColorSpace(.sRGB), expected, name.rawValue)
                    }
                }
            }
        }
    }

    func testNativeChromeUsesDarkAppearanceEvenUnderAqua() async throws {
        try await MainActor.run {
            // Offscreen only: no status item or AuraShot app launch.
            _ = NSApplication.shared
            let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = try XCTUnwrap(NSAppearance(named: .aqua))
            let parent = NSView()
            window.contentView = parent
            let toolStrip = ToolStripView(frame: .zero)
            parent.addSubview(toolStrip)
            let modes: [NSAppearance.Name] = [.aqua, .darkAqua]
            XCTAssertEqual(parent.effectiveAppearance.bestMatch(from: modes), .aqua)
            XCTAssertEqual(toolStrip.effectiveAppearance.bestMatch(from: modes), .darkAqua)

            ShotTheme.configureWindow(window)
            XCTAssertEqual(parent.effectiveAppearance.bestMatch(from: modes), .darkAqua)
            XCTAssertEqual(window.backgroundColor, ShotTheme.Window.canvas)
        }
    }

    func testTextAndControlsMeetContrastTargets() throws {
        typealias Window = ShotTheme.Window
        typealias Preferences = ShotTheme.Preferences
        let textPairs = [
            (Window.ink, Window.canvas), (Window.ink, Window.surface),
            (Window.secondary, Window.surface), (Window.secondary, Window.hover),
            (Preferences.ink, Preferences.selection), (Preferences.ink, Preferences.key),
            (Window.success, Window.surface), (Window.warning, Window.surface), (Window.error, Window.surface),
            (ShotTheme.accent, Window.canvas),
            (ShotTheme.onAccent, ShotTheme.accent), (ShotTheme.onAccent, ShotTheme.accentHover),
            (ShotTheme.onAccent, ShotTheme.accentPressed),
        ]
        for (ink, fill) in textPairs {
            XCTAssertGreaterThanOrEqual(try Self.contrast(ink, fill), 4.5, "\(ink) on \(fill)")
        }
        let controlPairs = [
            (Preferences.controlEdge, Preferences.surface), (Preferences.controlEdge, Preferences.hover),
            (ShotTheme.accent, Window.selection),
        ]
        for (edge, fill) in controlPairs {
            XCTAssertGreaterThanOrEqual(try Self.contrast(edge, fill), 3, "\(edge) on \(fill)")
        }
    }

    private static func contrast(_ foreground: NSColor, _ background: NSColor) throws -> CGFloat {
        func luminance(_ color: NSColor) throws -> CGFloat {
            let rgb = try XCTUnwrap(color.usingColorSpace(.sRGB))
            func linear(_ component: CGFloat) -> CGFloat {
                component <= 0.04045 ? component / 12.92 : pow((component + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent) + 0.0722 * linear(rgb.blueComponent)
        }
        let a = try luminance(foreground)
        let b = try luminance(background)
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }
}

final class SettingsFormLayoutTests: XCTestCase {
    func testAllPagesFitTheMinimumWidthAndDenseFormsCanScroll() async throws {
        try await MainActor.run {
            // Exercise both overlay (trackpad) and legacy (mouse / headless CI)
            // scrollbars so vertical scroller reservation never leaves the
            // document wider than the viewport.
            for scrollerStyle in [NSScroller.Style.overlay, .legacy] {
                // Lay out real settings views offscreen; don't launch the menu-bar app.
                let controller = SettingsWindowController()
                let content = controller.buildContent()
                content.frame = NSRect(origin: .zero, size: SettingsWindowController.minimumContentSize)

                let pages: [(title: String, switches: Int, recorders: Int, scrolls: Bool)] = [
                    ("通用", 1, 0, false), ("截图", 1, 3, true), ("存储", 1, 0, true),
                    ("文字识别", 0, 0, true), ("翻译", 0, 0, true),
                ]
                for (title, switchCount, recorderCount, scrolls) in pages {
                    let selector = try XCTUnwrap(Self.descendants(of: content, matching: NSButton.self)
                        .first { $0.title == title })
                    selector.performClick(nil)
                    let viewport = try XCTUnwrap(Self.descendants(of: content, matching: NSScrollView.self).first)
                    viewport.scrollerStyle = scrollerStyle
                    content.layoutSubtreeIfNeeded()

                    let document = try XCTUnwrap(viewport.documentView)
                    let label = "\(title) (\(scrollerStyle == .legacy ? "legacy" : "overlay"))"
                    XCTAssertGreaterThan(viewport.contentSize.width, 0, label)
                    XCTAssertEqual(document.frame.width, viewport.contentSize.width, accuracy: 1, label)
                    XCTAssertEqual(document.frame.height > viewport.contentSize.height, scrolls, label)
                    if scrolls {
                        let bottom = document.frame.height - viewport.contentSize.height
                        viewport.contentView.scroll(to: NSPoint(x: 0, y: bottom))
                        viewport.reflectScrolledClipView(viewport.contentView)
                        content.layoutSubtreeIfNeeded()
                        XCTAssertEqual(viewport.documentVisibleRect.maxY, document.bounds.maxY, accuracy: 1, label)
                    }
                    XCTAssertEqual(Self.descendants(of: document, matching: NSSwitch.self).count, switchCount, label)
                    XCTAssertEqual(Self.descendants(of: document, matching: HotkeyRecorderView.self).count, recorderCount, label)
                    if title == "翻译" {
                        let key = try XCTUnwrap(Self.descendants(of: document, matching: NSSecureTextField.self).first)
                        XCTAssertGreaterThan(key.frame.width, 100)
                        XCTAssertTrue(key.stringValue.isEmpty)
                    }
                }
            }
        }
    }

    func testLocalReadoutsFillTheSpaceBeforeTheirActions() async throws {
        try await MainActor.run {
            let controller = SettingsWindowController()
            let content = controller.buildContent()
            let minimum = SettingsWindowController.minimumContentSize
            content.frame = NSRect(origin: .zero, size: minimum)

            let pages: [(title: String, rows: [(title: String, actions: [String], text: String)])] = [
                ("文字识别", [
                    ("引擎程序", ["选择 OCR 引擎程序"], "自动选择 mllm_server"),
                    ("模型目录", ["选择 OCR 模型目录"], "~/Library/Application Support/AuraShot/models/paddleocr-vl-1.8"),
                    ("服务状态", ["重启本地 OCR 服务"], "运行中 · 本应用 · 端口 18080"),
                ]),
                ("翻译", [
                    ("GGUF 模型", ["选择翻译模型文件", "自动选择翻译模型"], "自动：Hy-MT3-1.8B-Q8_0.gguf"),
                ]),
            ]
            for page in pages {
                let selector = try XCTUnwrap(Self.descendants(of: content, matching: NSButton.self)
                    .first { $0.title == page.title })
                selector.performClick(nil)
                let viewport = try XCTUnwrap(Self.descendants(of: content, matching: NSScrollView.self).first)
                let document = try XCTUnwrap(viewport.documentView)
                let fields = Self.descendants(of: document, matching: NSTextField.self)
                let buttons = Self.descendants(of: document, matching: NSButton.self)
                let readouts = try page.rows.map { row in
                    let title = try XCTUnwrap(fields.first { $0.stringValue == row.title })
                    let copy = try XCTUnwrap(title.superview)
                    let value = try XCTUnwrap(Self.descendants(of: copy, matching: NSTextField.self).first { $0 !== title })
                    let actions = try row.actions.map { label in
                        try XCTUnwrap(buttons.first { $0.accessibilityLabel() == label })
                    }
                    value.stringValue = row.text
                    return (row.title, value, actions)
                }

                for width in [minimum.width, 800] {
                    content.setFrameSize(NSSize(width: width, height: minimum.height))
                    content.layoutSubtreeIfNeeded()
                    for (title, value, actions) in readouts {
                        let action = try XCTUnwrap(actions.first)
                        let valueRect = try Self.alignmentRect(of: value, in: document)
                        let actionRect = try Self.alignmentRect(of: action, in: document)
                        let message = "\(page.title) · \(title) at \(width) pt"
                        XCTAssertEqual(actionRect.minX - valueRect.maxX, ShotTheme.Preferences.rowInset, accuracy: 1, message)
                        for button in actions {
                            XCTAssertGreaterThanOrEqual(button.bounds.width + 1, button.intrinsicContentSize.width, message)
                        }
                        // The default OCR directory may need middle truncation at the minimum width.
                        if title != "模型目录" || width > minimum.width {
                            XCTAssertGreaterThanOrEqual(value.bounds.width + 1, value.intrinsicContentSize.width, message)
                        }
                    }
                }

                // Very long paths and diagnostics should truncate rather than steal space from actions.
                content.setFrameSize(minimum)
                for (_, value, _) in readouts {
                    value.stringValue += String(repeating: "/long-component", count: 12)
                }
                content.layoutSubtreeIfNeeded()
                for (title, value, actions) in readouts {
                    let message = "\(page.title) · \(title) with a long value"
                    let valueRect = try Self.alignmentRect(of: value, in: document)
                    let firstAction = try XCTUnwrap(actions.first)
                    let actionRect = try Self.alignmentRect(of: firstAction, in: document)
                    XCTAssertGreaterThan(valueRect.width, 200, message)
                    XCTAssertLessThan(value.bounds.width, value.intrinsicContentSize.width, message)
                    XCTAssertEqual(actionRect.minX - valueRect.maxX, ShotTheme.Preferences.rowInset, accuracy: 1, message)
                    for button in actions {
                        XCTAssertGreaterThanOrEqual(button.bounds.width + 1, button.intrinsicContentSize.width, message)
                    }
                }
            }
        }
    }

    func testBlankCloudFieldKeepsTheCurrentConfiguration() async throws {
        try await MainActor.run {
            let defaults = UserDefaults.standard
            let keys = ["translation.openAIBaseURL", "translation.openAIModel"]
            let previous = keys.map { ($0, defaults.object(forKey: $0)) }
            defer {
                for (key, value) in previous {
                    defaults.set(value, forKey: key)
                }
            }
            let settings = Settings.shared
            let existingURL = "https://translation.example.com/v1"
            settings.openAIBaseURL = existingURL
            settings.openAIModel = "configured-model"

            let controller = SettingsWindowController()
            let content = controller.buildContent()
            let translation = try XCTUnwrap(Self.descendants(of: content, matching: NSButton.self)
                .first { $0.title == "翻译" })
            translation.performClick(nil)
            let fields = Self.descendants(of: content, matching: NSTextField.self)
            let address = try XCTUnwrap(fields.first { $0.isEditable && $0.accessibilityLabel() == "API 地址" })
            let model = try XCTUnwrap(fields.first { $0.isEditable && $0.accessibilityLabel() == "模型名称" })

            address.stringValue = "   "
            address.sendAction(address.action, to: address.target)
            XCTAssertEqual(address.stringValue, existingURL)
            XCTAssertTrue(address.toolTip?.hasPrefix(existingURL) == true)
            XCTAssertEqual(address.lineBreakMode, .byTruncatingMiddle)
            XCTAssertEqual(settings.openAIBaseURL, existingURL)
            XCTAssertEqual(settings.openAIModel, "configured-model")

            let replacementURL = "https://translation.example.com/very/long/api/prefix/for/testing/v1/chat/completions"
            address.stringValue = " \(replacementURL) "
            address.sendAction(address.action, to: address.target)
            XCTAssertEqual(address.stringValue, replacementURL)
            XCTAssertTrue(address.toolTip?.hasPrefix(replacementURL) == true)
            XCTAssertEqual(settings.openAIBaseURL, replacementURL)

            model.stringValue = " replacement-model "
            model.sendAction(model.action, to: model.target)
            XCTAssertEqual(model.stringValue, "replacement-model")
            XCTAssertEqual(settings.openAIModel, "replacement-model")
            XCTAssertEqual(settings.openAIBaseURL, replacementURL)
        }
    }

    @MainActor private static func alignmentRect(of view: NSView, in container: NSView) throws -> NSRect {
        try XCTUnwrap(view.superview).convert(view.alignmentRect(forFrame: view.frame), to: container)
    }

    @MainActor private static func descendants<T: NSView>(of view: NSView, matching type: T.Type) -> [T] {
        view.subviews.flatMap { child in
            (child as? T).map { [$0] } ?? descendants(of: child, matching: type)
        }
    }
}

/// CG↔NS coordinate conversions (design doc §6.2: "单元测试覆盖（含
/// 主屏在左/右/上、负坐标排列）"). The pure primaryHeight-taking
/// overloads keep NSScreen out of the test process.
final class CoordinateSpaceTests: XCTestCase {
    private let primary: CGFloat = 1440

    func testPointRoundTrip() {
        let cg = CGPoint(x: 500, y: 300)
        let ns = CoordinateSpace.pointToNS(cg, primaryHeight: primary)
        XCTAssertEqual(ns, NSPoint(x: 500, y: 1140))
        XCTAssertEqual(CoordinateSpace.pointToCG(ns, primaryHeight: primary), cg)
    }

    func testNegativeCoordinatesForLeftSecondaryDisplay() {
        // A display left of the primary has negative x in BOTH spaces.
        let cg = CGPoint(x: -1200, y: 100)
        let ns = CoordinateSpace.pointToNS(cg, primaryHeight: primary)
        XCTAssertEqual(ns, NSPoint(x: -1200, y: 1340))
        XCTAssertEqual(CoordinateSpace.pointToCG(ns, primaryHeight: primary), cg)
    }

    func testRectFlipUsesMaxY() {
        // CG rect (y-down) spans y 50...150 → NS (y-up) minY = 1440-150.
        let cg = CGRect(x: 100, y: 50, width: 200, height: 100)
        let ns = CoordinateSpace.rectToNS(cg, primaryHeight: primary)
        XCTAssertEqual(ns, NSRect(x: 100, y: 1290, width: 200, height: 100))
        XCTAssertEqual(CoordinateSpace.rectToCG(ns, primaryHeight: primary), cg)
    }

    func testRectAbovePrimary() {
        // A display stacked ABOVE the primary has negative CG y and an
        // NS minY starting at primaryHeight.
        let cg = CGRect(x: 0, y: -1080, width: 1920, height: 1080)
        let ns = CoordinateSpace.rectToNS(cg, primaryHeight: primary)
        XCTAssertEqual(ns, NSRect(x: 0, y: 1440, width: 1920, height: 1080))
        XCTAssertEqual(CoordinateSpace.rectToCG(ns, primaryHeight: primary), cg)
    }
}

// MARK: - Bitmap helpers for the output-stage tests

/// A solid-color CGImage in the given color space (Quartz y-up).
private func makeSolidImage(
    width: Int,
    height: Int,
    r: CGFloat,
    g: CGFloat,
    b: CGFloat,
    space: CGColorSpace,
) -> CGImage {
    let context = CGContext(
        data: nil, width: width, height: height,
        bitsPerComponent: 8, bytesPerRow: 0, space: space,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
    )!
    // NB: setFillColor(_ components:) silently no-ops here (the fresh
    // context's default fill color space isn't RGB); an explicit CGColor
    // in the context's own space is the reliable form.
    context.setFillColor(CGColor(colorSpace: space, components: [r, g, b, 1])!)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return context.makeImage()!
}

/// Reads a pixel at QUARTZ (y-up) coordinates, tolerating no layout
/// surprises: bitmap memory is top-row-first, so memory row = h-1-y.
private func pixel(of image: CGImage, x: Int, y: Int) -> (r: Int, g: Int, b: Int, a: Int) {
    let space = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
    let context = CGContext(
        data: nil, width: image.width, height: image.height,
        bitsPerComponent: 8, bytesPerRow: 0, space: space,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
    )!
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    let data = context.data!.assumingMemoryBound(to: UInt8.self)
    let offset = ((image.height - 1 - y) * image.width + x) * 4
    return (Int(data[offset]), Int(data[offset + 1]), Int(data[offset + 2]), Int(data[offset + 3]))
}

private let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

private func isReddish(_ p: (r: Int, g: Int, b: Int, a: Int)) -> Bool {
    p.r > 180 && p.g < 140 && p.b < 140
}

private func isBluish(_ p: (r: Int, g: Int, b: Int, a: Int)) -> Bool {
    p.b > 200 && p.r < 80
}

/// Output-stage geometry: annotations must land where the user saw
/// them (crop offset + y-flip), and the output must keep the source
/// image's color space (Display P3 screenshots must not flatten to
/// device RGB).
final class ImageCompositorTests: XCTestCase {
    private func blueBase(_ size: Int = 8) -> CGImage {
        makeSolidImage(width: size, height: size, r: 0, g: 0, b: 1, space: sRGB)
    }

    func testStrokeLandsAtExpectedQuartzPosition() throws {
        let base = blueBase()
        let annotation = Annotation(
            tool: .rectangle,
            start: CGPoint(x: 1, y: 1),
            end: CGPoint(x: 7, y: 7),
        )
        let output = ImageCompositor.composite(
            base: base,
            crop: CGRect(x: 0, y: 0, width: 8, height: 8),
            imageHeight: 8,
            scale: 1,
            annotations: [annotation],
        )
        XCTAssertNotNil(output)
        // Left-edge midpoint is on the stroke…
        XCTAssertTrue(try isReddish(pixel(of: XCTUnwrap(output), x: 1, y: 4)))
        // …and the interior is untouched base. (The 2.5pt stroke
        // legitimately spills onto the image's outermost pixels from
        // the rect's corners, so no corner assertions here.)
        XCTAssertTrue(try isBluish(pixel(of: XCTUnwrap(output), x: 4, y: 4)))
        XCTAssertTrue(try isBluish(pixel(of: XCTUnwrap(output), x: 3, y: 3)))
    }

    func testHorizontalLineLocksYFlip() throws {
        let base = blueBase()
        // A horizontal line near the TOP of y-up space (y = 7): a
        // y-flip bug would mirror it to y = 0/1.
        let annotation = Annotation(
            tool: .line,
            start: CGPoint(x: 1, y: 7),
            end: CGPoint(x: 7, y: 7),
        )
        let output = try XCTUnwrap(ImageCompositor.composite(
            base: base,
            crop: CGRect(x: 0, y: 0, width: 8, height: 8),
            imageHeight: 8,
            scale: 1,
            annotations: [annotation],
        ))
        XCTAssertTrue(isReddish(pixel(of: output, x: 4, y: 7)))
        XCTAssertTrue(isBluish(pixel(of: output, x: 4, y: 1)))
    }

    func testCropOffsetAndY0Translation() throws {
        // Base is the 8×8 crop TAKEN FROM pixel rect (4,4,8,8) of a
        // 16×16 source. An annotation at view (5,5)-(11,11) must land
        // on output pixels (1,1)-(7,7): translate(-crop.minX, -y0)
        // with y0 = imageHeight - crop.maxY = 16 - 12 = 4.
        let base = blueBase()
        let annotation = Annotation(
            tool: .rectangle,
            start: CGPoint(x: 5, y: 5),
            end: CGPoint(x: 11, y: 11),
        )
        let output = try XCTUnwrap(ImageCompositor.composite(
            base: base,
            crop: CGRect(x: 4, y: 4, width: 8, height: 8),
            imageHeight: 16,
            scale: 1,
            annotations: [annotation],
        ))
        XCTAssertTrue(isReddish(pixel(of: output, x: 1, y: 4)))
        XCTAssertTrue(isBluish(pixel(of: output, x: 4, y: 4)))
        XCTAssertTrue(isBluish(pixel(of: output, x: 3, y: 3)))
    }

    func testScaleMultipliesAnnotationCoordinates() throws {
        // scale 2: view point (2,2)-(6,6) → pixels (4,4)-(12,12); the
        // 2.5pt stroke scales to 5px with the CTM. (The rect must be
        // big enough that a clear interior survives the scaled stroke.)
        let base = makeSolidImage(width: 16, height: 16, r: 0, g: 0, b: 1, space: sRGB)
        let annotation = Annotation(
            tool: .rectangle,
            start: CGPoint(x: 2, y: 2),
            end: CGPoint(x: 6, y: 6),
        )
        let output = try XCTUnwrap(ImageCompositor.composite(
            base: base,
            crop: CGRect(x: 0, y: 0, width: 16, height: 16),
            imageHeight: 16,
            scale: 2,
            annotations: [annotation],
        ))
        XCTAssertTrue(isReddish(pixel(of: output, x: 4, y: 8)))
        XCTAssertTrue(isBluish(pixel(of: output, x: 8, y: 8)))
    }

    func testOutputPreservesSourceColorSpace() throws {
        let p3 = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let base = makeSolidImage(width: 8, height: 8, r: 1, g: 0, b: 0, space: p3)
        let output = try XCTUnwrap(ImageCompositor.composite(
            base: base,
            crop: CGRect(x: 0, y: 0, width: 8, height: 8),
            imageHeight: 8,
            scale: 1,
            annotations: [],
        ))
        XCTAssertEqual(output.colorSpace, base.colorSpace)
    }
}

final class FrameDecoratorTests: XCTestCase {
    func testPaddingTransparencyAndCenterPixel() throws {
        let base = makeSolidImage(width: 8, height: 8, r: 0, g: 0, b: 1, space: sRGB)
        let output = try XCTUnwrap(FrameDecorator.apply(to: base, scale: 1))
        // pad = 40pt × scale 1 on each side.
        XCTAssertEqual(output.width, 8 + 80)
        XCTAssertEqual(output.height, 8 + 80)
        // Far corner stays transparent (shadow must not reach it).
        XCTAssertLessThan(pixel(of: output, x: 0, y: 0).a, 5)
        // The capture sits centered, unmodified.
        XCTAssertTrue(isBluish(pixel(of: output, x: 44, y: 44)))
    }

    func testScaleScalesPadding() throws {
        let base = makeSolidImage(width: 8, height: 8, r: 0, g: 0, b: 1, space: sRGB)
        let output = try XCTUnwrap(FrameDecorator.apply(to: base, scale: 2))
        XCTAssertEqual(output.width, 8 + 160)
        XCTAssertEqual(output.height, 8 + 160)
        XCTAssertTrue(isBluish(pixel(of: output, x: 84, y: 84)))
    }

    func testOutputPreservesSourceColorSpace() throws {
        let p3 = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let base = makeSolidImage(width: 8, height: 8, r: 1, g: 0, b: 0, space: p3)
        let output = try XCTUnwrap(FrameDecorator.apply(to: base, scale: 1))
        XCTAssertEqual(output.colorSpace, base.colorSpace)
    }
}

final class FilenamePatternTests: XCTestCase {
    func testDefaultPatternRenders() {
        let name = Settings.renderFileName(
            pattern: Settings.defaultFilenamePattern,
            date: Date(timeIntervalSince1970: 1_700_000_000),
        )
        XCTAssertTrue(name.hasPrefix("AuraShot-"))
        XCTAssertTrue(name.hasSuffix(".png"))
        XCTAssertEqual(name.count, "AuraShot-20231114-221313.png".count)
    }

    func testUnsafeCharactersAreSanitized() {
        let name = Settings.renderFileName(pattern: "yyyy/MM/dd HH:mm:ss")
        XCTAssertFalse(name.contains("/"))
        XCTAssertFalse(name.contains(":"))
        XCTAssertTrue(name.hasSuffix(".png"))
    }

    func testEmptyPatternFallsBack() {
        let name = Settings.renderFileName(pattern: "''")
        XCTAssertFalse(name.isEmpty)
        XCTAssertTrue(name.hasSuffix(".png"))
    }
}

final class AutoSnapPolicyTests: XCTestCase {
    private let rootRect = CGRect(x: 0, y: 0, width: 400, height: 300)
    private let containerRect = CGRect(x: 20, y: 20, width: 360, height: 260)
    private let leafRect = CGRect(x: 60, y: 60, width: 100, height: 80)

    private func makeRoot(children: [AutoSnapNode]? = nil) -> AutoSnapNode {
        AutoSnapNode(
            rect: rootRect,
            name: "Window",
            children: children ?? [
                AutoSnapNode(rect: containerRect, name: "Container", children: [
                    AutoSnapNode(rect: leafRect, name: "Leaf"),
                ]),
                AutoSnapNode(rect: CGRect(x: 50, y: 50, width: 120, height: 100), name: "Small"),
            ],
        )
    }

    func testHoverNeverImplicitlyDescends() {
        var policy = AutoSnapPolicy(roots: [makeRoot()])
        XCTAssertEqual(policy.hover(at: CGPoint(x: 80, y: 80))?.rect, rootRect)
        XCTAssertEqual(policy.depth, 1)
        XCTAssertEqual(policy.hover(at: CGPoint(x: 100, y: 100))?.rect, rootRect)
        XCTAssertEqual(policy.depth, 1)
    }

    func testDescendChoosesSmallestDirectChildThenNestedChild() {
        var policy = AutoSnapPolicy(roots: [makeRoot()])
        policy.hover(at: CGPoint(x: 80, y: 80))
        XCTAssertEqual(policy.descend(at: CGPoint(x: 80, y: 80))?.name, "Small")
        XCTAssertEqual(policy.depth, 2)

        policy.ascend(at: CGPoint(x: 80, y: 80))
        policy.hover(at: CGPoint(x: 250, y: 200))
        XCTAssertEqual(policy.descend(at: CGPoint(x: 250, y: 200))?.name, "Container")
        policy.hover(at: CGPoint(x: 100, y: 100))
        // The pointer left Container? It is still inside, so the selected node
        // remains stable even though Small also contains the new pointer.
        XCTAssertEqual(policy.current?.name, "Container")
    }

    func testNestedDescendAndAscend() {
        let root = AutoSnapNode(rect: rootRect, name: "Window", children: [
            AutoSnapNode(rect: containerRect, name: "Container", children: [
                AutoSnapNode(rect: leafRect, name: "Leaf"),
            ]),
        ])
        var policy = AutoSnapPolicy(roots: [root])
        policy.hover(at: CGPoint(x: 100, y: 100))
        policy.descend(at: CGPoint(x: 100, y: 100))
        XCTAssertEqual(policy.descend(at: CGPoint(x: 100, y: 100))?.name, "Leaf")
        XCTAssertEqual(policy.depth, 3)
        XCTAssertEqual(policy.ascend(at: CGPoint(x: 100, y: 100))?.name, "Container")
        XCTAssertEqual(policy.ascend(at: CGPoint(x: 100, y: 100))?.name, "Window")
        XCTAssertEqual(policy.depth, 1)
    }

    func testLeavingChildFallsBackToRootInsteadOfSibling() {
        var policy = AutoSnapPolicy(roots: [makeRoot()])
        policy.hover(at: CGPoint(x: 250, y: 200))
        XCTAssertEqual(policy.descend(at: CGPoint(x: 250, y: 200))?.name, "Container")
        policy.hover(at: CGPoint(x: 10, y: 10))
        XCTAssertEqual(policy.current?.name, "Window")
        XCTAssertEqual(policy.depth, 1)
    }

    func testInvalidChildrenAreIgnored() {
        let root = AutoSnapNode(rect: rootRect, name: "Window", children: [
            AutoSnapNode(rect: rootRect, name: "Same area"),
            AutoSnapNode(rect: CGRect(x: 390, y: 20, width: 100, height: 100), name: "Outside"),
        ])
        var policy = AutoSnapPolicy(roots: [root])
        policy.hover(at: CGPoint(x: 395, y: 30))
        policy.descend(at: CGPoint(x: 395, y: 30))
        XCTAssertEqual(policy.current?.name, "Window")
        XCTAssertEqual(policy.depth, 1)
    }

    func testAsyncHierarchyDoesNotChangePreviewUntilExplicitDescend() {
        var policy = AutoSnapPolicy(roots: [AutoSnapNode(rect: rootRect, name: "Window")])
        policy.hover(at: CGPoint(x: 100, y: 100))
        policy.replaceRoot(at: 0, with: makeRoot(), at: CGPoint(x: 100, y: 100))
        XCTAssertEqual(policy.current?.name, "Window")
        XCTAssertEqual(policy.depth, 1)
        XCTAssertEqual(policy.descend(at: CGPoint(x: 100, y: 100))?.name, "Small")
    }
}

/// Profiling output sweeper: brpc never deletes its /hotspots/* dumps, so
/// AuraShot prunes them by age while always keeping the newest few.
final class ProfilingStorageTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("aurashot-profiling-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// Creates a fake profile pair (`<stamp>.cpu` file + `.cache` dir) and
    /// stamps both with `date` as their modification time.
    private func makeProfile(in dir: URL, stamp: String, date: Date) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let profile = dir.appendingPathComponent("\(stamp).cpu")
        let cache = dir.appendingPathComponent("\(stamp).cpu.cache")
        fm.createFile(atPath: profile.path, contents: Data("profile".utf8))
        try fm.createDirectory(at: cache, withIntermediateDirectories: true)
        fm.createFile(atPath: cache.appendingPathComponent("cache.dot").path, contents: Data("dot".utf8))
        try fm.setAttributes([.modificationDate: date], ofItemAtPath: profile.path)
        try fm.setAttributes([.modificationDate: date], ofItemAtPath: cache.path)
    }

    private func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    func testKeepsNewestProfilesAndDeletesOldOnes() throws {
        let dir = root.appendingPathComponent("checksum1")
        let now = Date()
        // 8 profiles: stamps 100001..100008, 1 minute apart, one hour old.
        // 3 of them are older than the 7-day retention window.
        for i in 1 ... 8 {
            let stamp = String(format: "20261201.1000%02d", i)
            let age: TimeInterval = i <= 3 ? 30 * 24 * 3600 : 3600
            try makeProfile(in: dir, stamp: stamp, date: now.addingTimeInterval(-age))
        }
        // Files brpc writes at the root (pprof.pl) must never be touched.
        let pprof = root.appendingPathComponent("pprof.pl")
        FileManager.default.createFile(atPath: pprof.path, contents: Data())

        ProfilingStorage.prune(
            in: root,
            retention: 7 * 24 * 3600,
            keepNewest: 5,
            now: now,
        )

        for i in 4 ... 8 {
            let stamp = String(format: "20261201.1000%02d", i)
            XCTAssertTrue(exists(dir.appendingPathComponent("\(stamp).cpu")), "kept \(stamp)")
            XCTAssertTrue(exists(dir.appendingPathComponent("\(stamp).cpu.cache")), "kept \(stamp) cache")
        }
        for i in 1 ... 3 {
            let stamp = String(format: "20261201.1000%02d", i)
            XCTAssertFalse(exists(dir.appendingPathComponent("\(stamp).cpu")), "pruned \(stamp)")
            XCTAssertFalse(exists(dir.appendingPathComponent("\(stamp).cpu.cache")), "pruned \(stamp) cache")
        }
        XCTAssertTrue(exists(pprof))
    }

    func testRecentProfilesBeyondNewestAreKept() throws {
        let dir = root.appendingPathComponent("checksum1")
        let now = Date()
        // All 8 within retention: newest 5 are kept by count, the other 3
        // by age — nothing may be deleted.
        for i in 1 ... 8 {
            let stamp = String(format: "20261201.1000%02d", i)
            try makeProfile(in: dir, stamp: stamp, date: now.addingTimeInterval(-3600))
        }

        ProfilingStorage.prune(in: root, retention: 7 * 24 * 3600, keepNewest: 5, now: now)

        for i in 1 ... 8 {
            let stamp = String(format: "20261201.1000%02d", i)
            XCTAssertTrue(exists(dir.appendingPathComponent("\(stamp).cpu")), "kept \(stamp)")
            XCTAssertTrue(exists(dir.appendingPathComponent("\(stamp).cpu.cache")), "kept \(stamp)")
        }
    }

    func testEmptiedChecksumDirectoryIsRemoved() throws {
        let dir = root.appendingPathComponent("checksum1")
        let now = Date()
        // 6 old profiles, keepNewest=5: one profile (2 entries) is deleted,
        // but 5 remain, so the directory survives.
        for i in 1 ... 6 {
            let stamp = String(format: "20261201.1000%02d", i)
            try makeProfile(in: dir, stamp: stamp, date: now.addingTimeInterval(-30 * 24 * 3600))
        }
        ProfilingStorage.prune(in: root, retention: 7 * 24 * 3600, keepNewest: 5, now: now)
        XCTAssertTrue(exists(dir), "directory with kept profiles survives")

        // keepNewest=0 and everything stale → all entries pruned → dir gone.
        let staleDir = root.appendingPathComponent("checksum2")
        try makeProfile(in: staleDir, stamp: "20261201.100001", date: now.addingTimeInterval(-30 * 24 * 3600))
        ProfilingStorage.prune(in: root, retention: 7 * 24 * 3600, keepNewest: 0, now: now)
        XCTAssertFalse(exists(staleDir), "empty checksum dir is removed")
    }
}
