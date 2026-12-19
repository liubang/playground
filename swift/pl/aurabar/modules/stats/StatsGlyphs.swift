import AppKit

/// Presentation data, deliberately independent of live stores. Settings feeds
/// this same renderer with fixed samples.
enum MenuBarValue: Equatable {
    struct Memory: Equatable {
        let used: UInt64
        let total: UInt64

        var fraction: Double? {
            total == 0 ? nil : Double(used) / Double(total)
        }
    }

    case clock(String)
    case weather(symbol: String, temperature: String?, summary: String)
    case load(Int?, MetricState, device: String? = nil)
    case memory(Memory?, MetricState)
    case transfer(TransferReadings.Rates?, MetricState)
    case charge(Int?, MetricState, charging: Bool)
}

/// Compact vector glyphs with a shared optical box. Only alpha encodes emphasis;
/// the system supplies the ink color for the actual menu-bar background.
enum StatsGlyphs {
    private static let height: CGFloat = 18
    private static let iconBox: CGFloat = 16
    private static let gap: CGFloat = 3
    /// Keep the same margins as the calendar and weather items; extra width
    /// matters on displays with a notch.
    static let edgeMargin: CGFloat = 1

    private static let iconRect = NSRect(x: edgeMargin, y: (height - iconBox) / 2, width: iconBox, height: iconBox)
    /// Rounding just below a unit boundary can produce four digits.
    private static let widestCompactAmount = "1024M"
    private static let overviewGlyph = makeSymbol(MenuBarModule.overview.symbol)
    private static let clockGlyph = MenuBarGlyph.make()

    // MARK: - Shared runtime and preview renderer

    static func reading(
        for module: MenuBarModule,
        value: MenuBarValue?,
        style: MenuBarStyle,
        grouped: Bool = false,
    ) -> StatusItemReading {
        let showsReadings = style == .readings
        func label(_ image: NSImage, detail: String? = nil) -> StatusItemReading {
            StatusItemReading(image: image, description: detail.map { "\(module.title)：\($0)" } ?? module.title)
        }

        switch module {
        case .overview:
            return label(overviewGlyph)
        case .calendar:
            let text: String? = if case let .clock(value) = value {
                value
            } else {
                nil
            }
            if showsReadings, let text, !text.isEmpty {
                return label(makeClock(text), detail: text)
            }
            return label(clockGlyph)
        case .weather:
            let (symbol, temperature, summary): (String, String?, String) = if case let .weather(symbol, temperature, summary) = value {
                (symbol, temperature, summary)
            } else {
                ("cloud", nil, "待更新")
            }
            let icon = makeSymbol(symbol)
            let image = showsReadings ? makeLabeled(caption: nil, value: temperature, widestValue: "−100°") { rect in
                icon.draw(in: rect.insetBy(dx: -edgeMargin, dy: -1))
            } : icon
            return label(image, detail: summary)
        case .cpu, .gpu:
            guard showsReadings else { return label(makeSymbol(module.symbol)) }
            let (percent, state, device): (Int?, MetricState, String?) = if case let .load(percent, state, device) = value {
                (percent, state, device)
            } else {
                (nil, .collecting, nil)
            }
            let detail = percent.map { "\($0)%" + (device.map { " · \($0)" } ?? "") }
            let image = if grouped {
                makeStacked(caption: module.title, value: percent.map { "\($0)%" }, widestValue: "100%")
            } else {
                module == .cpu ? makeCPU(percent: percent) : makeGPU(percent: percent)
            }
            return label(image, detail: state.describe(detail))
        case .memory:
            guard showsReadings else { return label(makeSymbol(module.symbol)) }
            let (memory, state): (MenuBarValue.Memory?, MetricState) = if case let .memory(memory, state) = value {
                (memory, state)
            } else {
                (nil, .collecting)
            }
            let image = if grouped {
                makeStacked(caption: "MEM", value: memory.map { Formatters.bytes($0.used) }, widestValue: widestCompactAmount)
            } else {
                makeMemory(used: memory?.used, fraction: memory?.fraction)
            }
            return label(image, detail: state.describe(memory.map { Formatters.usagePair($0.used, $0.total) }))
        case .network, .disk:
            guard showsReadings else { return label(makeSymbol(module.symbol)) }
            let (rates, state): (TransferReadings.Rates?, MetricState) = if case let .transfer(rates, state) = value {
                (rates, state)
            } else {
                (nil, .collecting)
            }
            let detail = rates.map {
                "\(module == .network ? "上行" : "写入") \(Formatters.rate($0.outgoing, expanded: true)) · " +
                    "\(module == .network ? "下行" : "读取") \(Formatters.rate($0.incoming, expanded: true))"
            }
            let image = makeTransfer(rates: rates, isDisk: module == .disk, showsDrive: module == .disk && !grouped)
            return label(image, detail: state.describe(detail))
        case .battery:
            guard showsReadings else { return label(makeSymbol(module.symbol)) }
            let (percent, state, charging): (Int?, MetricState, Bool) = if case let .charge(percent, state, charging) = value {
                (percent, state, charging)
            } else {
                (nil, .collecting, false)
            }
            let detail = percent.map { "\($0)%" + (charging ? " · 充电中" : "") }
            return label(makeBattery(percent: percent, charging: charging), detail: state.describe(detail))
        }
    }

    /// Combine the readings visually, but expose only one status-bar action.
    static func composite(layout: ResolvedMenuBarLayout, values: [MenuBarModule: MenuBarValue]) -> StatusItemReading {
        let overview = reading(for: .overview, value: nil, style: layout.style)
        guard !layout.grouped.isEmpty else { return overview }
        let chips = layout.grouped.map { reading(for: $0, value: values[$0], style: layout.style, grouped: true) }
        let separatorX = overview.image.size.width + 2
        let spacing: CGFloat = 5
        let chipsStart = separatorX + spacing
        let chipsWidth = chips.reduce(CGFloat.zero) { $0 + $1.image.size.width }
        let width = chipsStart + chipsWidth + CGFloat(chips.count - 1) * spacing + 2
        let image = templateImage(width: width) {
            overview.image.draw(at: .zero, from: .zero, operation: .sourceOver, fraction: 1)
            NSColor.black.withAlphaComponent(0.28).setFill()
            NSRect(x: separatorX, y: 3, width: 1, height: 12).fill()
            var x = chipsStart
            for chip in chips {
                chip.image.draw(at: NSPoint(x: x, y: 0), from: .zero, operation: .sourceOver, fraction: 1)
                x += chip.image.size.width + spacing
            }
        }
        let description = ([overview.description] + chips.map(\.description)).joined(separator: " · ")
        return StatusItemReading(image: image, description: description)
    }

    private static func makeClock(_ text: String) -> NSImage {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular),
            .foregroundColor: NSColor.black,
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        let x = clockGlyph.size.width + gap
        return templateImage(width: ceil(x + size.width + edgeMargin)) {
            clockGlyph.draw(at: .zero, from: .zero, operation: .sourceOver, fraction: 1)
            drawText(text, x: x, y: (height - size.height) / 2, attributes: attrs)
        }
    }

    // MARK: - Utilization and charge

    static func makeCPU(percent: Int?) -> NSImage {
        makeLabeled(caption: "CPU", value: percent.map { "\($0)%" }, widestValue: "100%") { rect in
            let center = NSPoint(x: rect.midX, y: rect.midY)
            let radius: CGFloat = 5.75
            let start: CGFloat = 225
            let sweep: CGFloat = 270
            let track = NSBezierPath()
            track.appendArc(withCenter: center, radius: radius, startAngle: start, endAngle: start - sweep, clockwise: true)
            if percent == nil {
                track.setLineDash([1.5, 2.3], count: 2, phase: 0)
            }
            stroke(track, width: 1.9, opacity: percent == nil ? 0.58 : 0.32)

            guard let percent, percent > 0 else { return }
            let progress = NSBezierPath()
            progress.appendArc(
                withCenter: center, radius: radius, startAngle: start,
                endAngle: start - sweep * CGFloat(min(percent, 100)) / 100, clockwise: true,
            )
            stroke(progress, width: 1.9)
        }
    }

    static func makeMemory(_ memory: SystemSampler.MemoryBreakdown?) -> NSImage {
        makeMemory(used: memory?.used, fraction: memory?.fraction)
    }

    private static func makeMemory(used: UInt64?, fraction: Double?) -> NSImage {
        makeLabeled(caption: "MEM", value: used.map { Formatters.bytes($0) }, widestValue: widestCompactAmount) { rect in
            // A wide memory module and four contacts, not another generic gauge.
            let body = NSRect(x: rect.minX + 1.5, y: rect.midY - 3, width: 13, height: 8)
            let module = NSBezierPath(roundedRect: body, xRadius: 1.5, yRadius: 1.5)
            for offset: CGFloat in [-4.5, -1.5, 1.5, 4.5] {
                let x = body.midX + offset
                module.move(to: NSPoint(x: x, y: body.minY))
                module.line(to: NSPoint(x: x, y: body.minY - 2))
            }
            stroke(module, opacity: used == nil ? 0.58 : 1)
            drawLevel(fraction, in: body.insetBy(dx: 1.8, dy: 2.5))
        }
    }

    static func makeGPU(percent: Int?) -> NSImage {
        makeLabeled(caption: "GPU", value: percent.map { "\($0)%" }, widestValue: "100%") { rect in
            // Graphics use a display silhouette, making GPU distinct from RAM.
            let screen = NSRect(x: rect.minX + 1.5, y: rect.midY - 2, width: 13, height: 8)
            let display = NSBezierPath(roundedRect: screen, xRadius: 1.65, yRadius: 1.65)
            let standY = screen.minY - 3
            display.move(to: NSPoint(x: screen.midX, y: screen.minY))
            display.line(to: NSPoint(x: screen.midX, y: standY))
            display.move(to: NSPoint(x: screen.midX - 2.75, y: standY))
            display.line(to: NSPoint(x: screen.midX + 2.75, y: standY))
            stroke(display, opacity: percent == nil ? 0.58 : 1)
            drawLevel(percent.map { Double($0) / 100 }, in: screen.insetBy(dx: 1.8, dy: 2.5))
        }
    }

    static func makeBattery(percent: Int?, charging: Bool) -> NSImage {
        makeLabeled(caption: nil, value: percent.map { "\($0)%" }, widestValue: "100%") { rect in
            let body = NSRect(x: rect.minX + 1.75, y: rect.midY - 4.5, width: 11.75, height: 9)
            let opacity: CGFloat = percent == nil ? 0.58 : 1
            stroke(NSBezierPath(roundedRect: body, xRadius: 2, yRadius: 2), opacity: opacity)
            NSColor.black.withAlphaComponent(opacity).setFill()
            let terminal = NSRect(x: body.maxX + 0.65, y: body.midY - 1.6, width: 1.25, height: 3.2)
            NSBezierPath(roundedRect: terminal, xRadius: 0.6, yRadius: 0.6).fill()

            guard let percent else { return }
            if charging {
                // At 1x there's no room to put a legible bolt on top of a level
                // fill. The adjacent percentage still gives the exact charge.
                drawBolt(at: NSPoint(x: body.midX, y: body.midY))
            } else {
                drawLevel(Double(percent) / 100, in: body.insetBy(dx: 1.6, dy: 1.65), showsTrack: false)
            }
        }
    }

    private static func drawBolt(at center: NSPoint) {
        let bolt = NSBezierPath()
        bolt.move(to: NSPoint(x: center.x + 0.95, y: center.y + 3.15))
        bolt.line(to: NSPoint(x: center.x - 2.2, y: center.y - 0.35))
        bolt.line(to: NSPoint(x: center.x - 0.35, y: center.y - 0.35))
        bolt.line(to: NSPoint(x: center.x - 0.95, y: center.y - 3.15))
        bolt.line(to: NSPoint(x: center.x + 2.2, y: center.y + 0.35))
        bolt.line(to: NSPoint(x: center.x + 0.35, y: center.y + 0.35))
        bolt.close()
        NSColor.black.setFill()
        bolt.fill()
    }

    private static func drawLevel(_ fraction: Double?, in bounds: NSRect, showsTrack: Bool = true) {
        guard let fraction, fraction.isFinite else { return }
        let radius = min(1, bounds.height / 2)
        let track = NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius)
        if showsTrack {
            NSColor.black.withAlphaComponent(0.24).setFill()
            track.fill()
        }
        guard fraction > 0 else { return }
        NSGraphicsContext.saveGraphicsState()
        track.addClip()
        NSColor.black.setFill()
        NSRect(x: bounds.minX, y: bounds.minY, width: bounds.width * min(fraction, 1), height: bounds.height).fill()
        NSGraphicsContext.restoreGraphicsState()
    }

    private static func stroke(_ path: NSBezierPath, width: CGFloat = 1.3, opacity: CGFloat = 1) {
        path.lineWidth = width
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        NSColor.black.withAlphaComponent(opacity).setStroke()
        path.stroke()
    }

    // MARK: - Transfer rates

    static func makeNetwork(rates: TransferReadings.Rates?) -> NSImage {
        makeTransfer(rates: rates, isDisk: false, showsDrive: false)
    }

    static func makeDisk(rates: TransferReadings.Rates?) -> NSImage {
        makeTransfer(rates: rates, isDisk: true, showsDrive: true)
    }

    private static let driveGlyph = makeSymbol("internaldrive")
    private static let transferAttributes = textAttributes(size: 9)
    private static let transferValueWidth = textWidth(widestCompactAmount, transferAttributes)
    private static let diskMarkerWidth = ceil(max(textWidth("W", transferAttributes), textWidth("R", transferAttributes)))

    private static func makeTransfer(rates: TransferReadings.Rates?, isDisk: Bool, showsDrive: Bool) -> NSImage {
        let outgoing = transferText(rates?.outgoing)
        let incoming = transferText(rates?.incoming)
        let markerX = showsDrive ? edgeMargin + iconBox + gap : edgeMargin
        let markerWidth = isDisk ? diskMarkerWidth : 7
        let valueRight = markerX + markerWidth + 2 + ceil(transferValueWidth)
        return templateImage(width: valueRight + edgeMargin) {
            if showsDrive {
                driveGlyph.draw(in: NSRect(origin: .zero, size: driveGlyph.size))
            }
            // Right-align both tracks against the same edge so units and digits
            // never run into their direction markers as the readings change.
            for isOutgoing in [true, false] {
                let value = isOutgoing ? outgoing : incoming
                let rate = isOutgoing ? rates?.outgoing : rates?.incoming
                let opacity: CGFloat = (rate ?? 0) > 0 ? 1 : 0.62
                let y: CGFloat = isOutgoing ? 9.35 : 0.2
                let attributes = textAttributes(size: 9, opacity: opacity)
                if isDisk {
                    drawText(isOutgoing ? "W" : "R", x: markerX, y: y, attributes: attributes)
                } else {
                    drawArrow(up: isOutgoing, at: NSPoint(x: markerX + markerWidth / 2, y: y + 4.75), opacity: opacity)
                }
                drawText(value, x: valueRight - textWidth(value, attributes), y: y, attributes: attributes)
            }
        }
    }

    private static func transferText(_ rate: Double?) -> String {
        guard let rate, rate.isFinite, rate >= 0 else { return "—" }
        return rate > 0 && rate < 1 ? "<1" : Formatters.rate(rate)
    }

    private static func drawArrow(up: Bool, at center: NSPoint, opacity: CGFloat) {
        // Paired traffic arrows work for all sampled interfaces, not just Wi-Fi.
        let tipY = center.y + (up ? 2.75 : -2.75)
        let shoulderY = center.y + (up ? 0.5 : -0.5)
        let arrow = NSBezierPath()
        arrow.move(to: NSPoint(x: center.x, y: 2 * center.y - tipY))
        arrow.line(to: NSPoint(x: center.x, y: tipY))
        arrow.move(to: NSPoint(x: center.x - 2.25, y: shoulderY))
        arrow.line(to: NSPoint(x: center.x, y: tipY))
        arrow.line(to: NSPoint(x: center.x + 2.25, y: shoulderY))
        stroke(arrow, width: 1.25, opacity: opacity)
    }

    // MARK: - Optical sizing for system symbols

    /// Fit visible ink, rather than the variable margins of an SF Symbol, in
    /// the same box used by the custom glyphs. The width cap is for wide icons
    /// such as cloud and drive, which should not be stretched out of aspect.
    static func makeSymbol(_ name: String) -> NSImage {
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        else {
            return templateImage(width: iconBox + 2 * edgeMargin) {}
        }
        let ink = inkBounds(of: symbol) ?? NSRect(origin: .zero, size: symbol.size)
        let scale = min(14 / ink.height, 15.5 / ink.width)
        return templateImage(width: iconBox + 2 * edgeMargin) {
            symbol.draw(in: NSRect(
                x: iconRect.midX - ink.midX * scale,
                y: iconRect.midY - ink.midY * scale,
                width: symbol.size.width * scale,
                height: symbol.size.height * scale,
            ))
        }
    }

    /// Measure the alpha bounds of the symbol once at 2x, in y-up points.
    private static func inkBounds(of image: NSImage) -> NSRect? {
        let scale: CGFloat = 2
        let w = Int((image.size.width * scale).rounded(.up))
        let h = Int((image.size.height * scale).rounded(.up))
        guard w > 0, h > 0, let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0,
        ) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        let bounds = NSRect(x: 0, y: 0, width: CGFloat(w), height: CGFloat(h))
        NSGraphicsContext.current?.cgContext.clear(bounds)
        image.draw(in: bounds)
        NSGraphicsContext.restoreGraphicsState()
        guard let data = rep.bitmapData else { return nil }
        let bpp = rep.bitsPerPixel / 8
        var minX = w, minY = h, maxX = -1, maxY = -1
        for row in 0 ..< h {
            for col in 0 ..< w {
                if data[row * rep.bytesPerRow + col * bpp + 3] > 16 {
                    minX = min(minX, col)
                    maxX = max(maxX, col)
                    minY = min(minY, row)
                    maxY = max(maxY, row)
                }
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        return NSRect(
            x: CGFloat(minX) / scale,
            y: CGFloat(h - maxY - 1) / scale,
            width: CGFloat(maxX - minX + 1) / scale,
            height: CGFloat(maxY - minY + 1) / scale,
        )
    }

    // MARK: - Shared layout

    private static let captionAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 7, weight: .semibold),
        .foregroundColor: NSColor.black.withAlphaComponent(0.72),
        .kern: 0.3,
    ]

    private static func makeStacked(caption: String, value: String?, widestValue: String) -> NSImage {
        makeLabeled(caption: caption, value: value, widestValue: widestValue, drawIcon: nil)
    }

    private static func makeLabeled(
        caption: String?,
        value: String?,
        widestValue: String,
        drawIcon: ((NSRect) -> Void)?,
    ) -> NSImage {
        let valueAttrs = textAttributes(size: caption == nil ? 11 : 9.5, opacity: value == nil ? 0.62 : 1)
        let text = value ?? "—"
        let valueWidth = textWidth(text, valueAttrs)
        let captionWidth = caption.map { textWidth($0, captionAttributes) } ?? 0
        // Reserve a column for normal readings, rather than moving the menu
        // bar on every digit change. Grow only if necessary to avoid clipping.
        let columnWidth = ceil(max(textWidth(widestValue, valueAttrs), valueWidth, captionWidth))
        let textX = drawIcon == nil ? edgeMargin : edgeMargin + iconBox + gap
        return templateImage(width: textX + columnWidth + edgeMargin) {
            drawIcon?(iconRect)
            let valueX = textX + (columnWidth - valueWidth) / 2
            if let caption {
                drawText(caption, x: textX + (columnWidth - captionWidth) / 2, y: 9.8, attributes: captionAttributes)
                drawText(text, x: valueX, y: 0.25, attributes: valueAttrs)
            } else {
                let y = (height - (text as NSString).size(withAttributes: valueAttrs).height) / 2
                drawText(text, x: valueX, y: y, attributes: valueAttrs)
            }
        }
    }

    private static func templateImage(width: CGFloat, draw: @escaping () -> Void) -> NSImage {
        let image = NSImage(size: NSSize(width: width, height: height), flipped: false) { _ in
            draw()
            return true
        }
        image.isTemplate = true
        return image
    }

    private static func textAttributes(size: CGFloat, opacity: CGFloat = 1) -> [NSAttributedString.Key: Any] {
        [
            .font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: .medium),
            .foregroundColor: NSColor.black.withAlphaComponent(opacity),
        ]
    }

    private static func textWidth(_ text: String, _ attributes: [NSAttributedString.Key: Any]) -> CGFloat {
        (text as NSString).size(withAttributes: attributes).width
    }

    private static func drawText(_ text: String, x: CGFloat, y: CGFloat, attributes: [NSAttributedString.Key: Any]) {
        // Our image's coordinate system is y-up; the point is the line's lower left.
        (text as NSString).draw(at: NSPoint(x: x, y: y), withAttributes: attributes)
    }
}
