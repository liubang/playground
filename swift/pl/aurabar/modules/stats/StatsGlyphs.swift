import AppKit

/// Hand-drawn menu bar glyphs and readings, composited into template
/// images so they adapt to the menu bar's light/dark appearance.
/// Redrawn when the corresponding module publishes a reading.
///
/// Value strings never contain descenders (digits, %, K/M/G/T, arrows),
/// so the two text lines can be packed tightly without clipping.
///
/// Glyph sizing: every icon is drawn to a common optical envelope, so
/// even though the modules occupy identical boxes, no single glyph reads
/// bigger or smaller than its neighbors: CPU and GPU span 14pt, the
/// battery ~14×10.5, and memory and calendar ~12.5×13.5. `makeSymbol`
/// fits the weather and disk SF Symbols into the same optical envelope.
enum StatsGlyphs {
    private static let height: CGFloat = 18
    private static let iconBox: CGFloat = 16
    private static let gap: CGFloat = 3
    /// Uniform empty margin on both sides of every glyph image. AppKit
    /// spaces status items by a fixed amount, so the *perceived* gap
    /// between two modules is our edge margins on both neighbors plus
    /// that constant — identical margins across modules are what makes
    /// the bar read as evenly spaced. Kept at 1: evenness only needs
    /// *equal* margins, and every point counts on notched MacBooks
    /// where menu bar real estate overflows into the notch. MenuBarGlyph
    /// shares the constant.
    static let edgeMargin: CGFloat = 1

    // MARK: - CPU

    /// Donut gauge + "CPU" caption + percentage value.
    static func makeCPU(fraction: Double, value: String) -> NSImage {
        let fraction = min(max(fraction, 0), 1)
        return makeLabeled(caption: "CPU", value: value, valueWidthReference: "100%") { rect in
            // Inset 2.1 + half the 2.2pt stroke puts the left ink edge
            // at exactly 2pt, matching the other glyphs.
            let inset = rect.insetBy(dx: 2.1, dy: 2.1)
            let center = NSPoint(x: inset.midX, y: inset.midY)
            let radius = inset.width / 2

            let track = NSBezierPath(ovalIn: inset)
            track.lineWidth = 2.2
            NSColor.black.withAlphaComponent(0.28).setStroke()
            track.stroke()

            guard fraction > 0.005 else { return }
            let arc = NSBezierPath()
            arc.appendArc(
                withCenter: center,
                radius: radius,
                startAngle: 90,
                endAngle: 90 - 360 * fraction,
                clockwise: true,
            )
            arc.lineWidth = 2.2
            arc.lineCapStyle = .round
            NSColor.black.setStroke()
            arc.stroke()
        }
    }

    // MARK: - Memory

    /// Level vessel + "MEM" caption + used-bytes value.
    static func makeMemory(fraction: Double, value: String) -> NSImage {
        // "99.9G" is the widest bytes shape: between 10 and 99.9 of a
        // unit the formatter keeps one decimal, and the dot makes that
        // ~3pt wider than the 3-digit integer shape ("888G"). At 100+
        // the decimal is dropped ("128G"); 1TB+ RAM reads "1.5T" —
        // both shorter.
        makeLabeled(caption: "MEM", value: value, valueWidthReference: "99.9G") { rect in
            // Inset 1.75 + half the 1.5pt stroke puts the left ink edge
            // at exactly 2pt, matching the other glyphs.
            let inset = rect.insetBy(dx: 1.75, dy: 1.8)
            let vessel = NSBezierPath(roundedRect: inset, xRadius: 2.4, yRadius: 2.4)
            vessel.lineWidth = 1.5
            NSColor.black.setStroke()
            vessel.stroke()

            let inner = inset.insetBy(dx: 1.5, dy: 1.5)
            let fillHeight = inner.height * fraction
            guard fillHeight > 0.4 else { return }
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(roundedRect: inner, xRadius: 1.4, yRadius: 1.4).addClip()
            NSColor.black.setFill()
            NSRect(
                x: inner.minX,
                y: inner.minY,
                width: inner.width,
                height: fillHeight,
            ).fill()
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    // MARK: - Battery

    /// Battery outline, level and charging bolt, with a single percentage.
    static func makeBattery(fraction: Double, charging: Bool, value: String) -> NSImage {
        let fraction = min(max(fraction, 0), 1)
        return makeLabeled(caption: nil, value: value, valueWidthReference: "100%") { rect in
            let body = rect.insetBy(dx: 1.8, dy: 3.5)
            let outline = NSBezierPath(roundedRect: body, xRadius: 2.2, yRadius: 2.2)
            outline.lineWidth = 1.4
            NSColor.black.setStroke()
            outline.stroke()

            // Nub on the right edge, kept inside the icon box.
            let nub = NSRect(x: body.maxX + 0.5, y: body.midY - 1.9, width: 1.3, height: 3.8)
            NSColor.black.setFill()
            NSBezierPath(roundedRect: nub, xRadius: 0.7, yRadius: 0.7).fill()

            // Fill level.
            let inner = body.insetBy(dx: 1.4, dy: 1.4)
            let fillWidth = inner.width * fraction
            if fillWidth > 0.4 {
                NSColor.black.withAlphaComponent(charging ? 0.32 : 1).setFill()
                NSBezierPath(
                    roundedRect: NSRect(x: inner.minX, y: inner.minY, width: fillWidth, height: inner.height),
                    xRadius: 1,
                    yRadius: 1,
                ).fill()
            }

            if charging {
                let cx = body.midX
                let cy = body.midY
                let bolt = NSBezierPath()
                bolt.move(to: NSPoint(x: cx + 1.4, y: cy + 3.4))
                bolt.line(to: NSPoint(x: cx - 1.8, y: cy + 0.3))
                bolt.line(to: NSPoint(x: cx - 0.1, y: cy + 0.3))
                bolt.line(to: NSPoint(x: cx - 1.4, y: cy - 3.4))
                bolt.line(to: NSPoint(x: cx + 1.8, y: cy - 0.3))
                bolt.line(to: NSPoint(x: cx + 0.1, y: cy - 0.3))
                bolt.close()
                // A muted level fill keeps the bolt legible even when
                // the edge of the fill crosses the middle of the bolt.
                NSColor.black.setFill()
                bolt.fill()
            }
        }
    }

    // MARK: - GPU

    /// Keep the chip silhouette readable when idle; only the bar inside
    /// it changes with GPU utilization.
    static func makeGPU(fraction: Double, value: String) -> NSImage {
        let fraction = min(max(fraction, 0), 1)
        return makeLabeled(caption: "GPU", value: value, valueWidthReference: "100%") { rect in
            let body = rect.insetBy(dx: 3.1, dy: 3.1)
            let chip = NSBezierPath(roundedRect: body, xRadius: 2, yRadius: 2)
            let pinLength: CGFloat = 1.4
            let pinOffsets: [CGFloat] = [-2.5, 2.5]
            for offset in pinOffsets {
                let x = body.midX + offset
                let y = body.midY + offset
                chip.move(to: NSPoint(x: body.minX - pinLength, y: y))
                chip.line(to: NSPoint(x: body.minX, y: y))
                chip.move(to: NSPoint(x: body.maxX, y: y))
                chip.line(to: NSPoint(x: body.maxX + pinLength, y: y))
                chip.move(to: NSPoint(x: x, y: body.minY - pinLength))
                chip.line(to: NSPoint(x: x, y: body.minY))
                chip.move(to: NSPoint(x: x, y: body.maxY))
                chip.line(to: NSPoint(x: x, y: body.maxY + pinLength))
            }
            chip.lineWidth = 1.4
            chip.lineCapStyle = .round
            NSColor.black.setStroke()
            chip.stroke()

            let track = NSRect(x: body.minX + 1.8, y: body.midY - 1.1, width: body.width - 3.6, height: 2.2)
            let bar = NSBezierPath(roundedRect: track, xRadius: 1.1, yRadius: 1.1)
            NSColor.black.withAlphaComponent(0.28).setFill()
            bar.fill()
            if fraction > 0 {
                NSGraphicsContext.saveGraphicsState()
                bar.addClip()
                NSColor.black.setFill()
                NSRect(x: track.minX, y: track.minY, width: track.width * fraction, height: track.height).fill()
                NSGraphicsContext.restoreGraphicsState()
            }
        }
    }

    // MARK: - Network

    /// Upload over download. The arrows identify the module and stay
    /// visible even when the values are muted.
    static func makeNetwork(rates: TransferReadings.Rates?) -> NSImage {
        let upText = rates.map { Formatters.rate($0.outgoing) } ?? "—"
        let downText = rates.map { Formatters.rate($0.incoming) } ?? "—"
        let upAttrs = transferValueAttributes(rates?.outgoing)
        let downAttrs = transferValueAttributes(rates?.incoming)
        let arrowWidth = max(textWidth("↑", transferLabelAttributes), textWidth("↓", transferLabelAttributes))
        let valueX = edgeMargin + arrowWidth
        let width = valueX + transferValueWidth + edgeMargin

        let image = NSImage(size: NSSize(width: width, height: height), flipped: false) { _ in
            drawFlipped("↑", topLeft: NSPoint(x: edgeMargin, y: 9.6), attributes: transferLabelAttributes)
            drawFlipped("↓", topLeft: NSPoint(x: edgeMargin, y: 0.2), attributes: transferLabelAttributes)
            drawFlipped(upText, topLeft: NSPoint(x: valueX, y: 9.6), attributes: upAttrs)
            drawFlipped(downText, topLeft: NSPoint(x: valueX, y: 0.2), attributes: downAttrs)
            return true
        }
        image.isTemplate = true
        return image
    }

    // MARK: - Disk

    /// Normalize the drive outline once, not on every rate update.
    private static let driveGlyph = makeSymbol("internaldrive")

    /// Drive outline with write over read. The W/R labels distinguish
    /// disk activity from the network arrows and stay legible at low rates.
    static func makeDisk(rates: TransferReadings.Rates?) -> NSImage {
        let writeText = rates.map { Formatters.rate($0.outgoing) } ?? "—"
        let readText = rates.map { Formatters.rate($0.incoming) } ?? "—"
        let writeAttrs = transferValueAttributes(rates?.outgoing)
        let readAttrs = transferValueAttributes(rates?.incoming)
        let letterWidth = textWidth("W ", transferLabelAttributes)
        let width = edgeMargin + iconBox + gap + letterWidth + transferValueWidth + edgeMargin

        let image = NSImage(size: NSSize(width: width, height: height), flipped: false) { _ in
            driveGlyph.draw(in: NSRect(origin: .zero, size: driveGlyph.size))
            let letterX = edgeMargin + iconBox + gap
            let valueRight = width - edgeMargin
            let writeX = valueRight - textWidth(writeText, writeAttrs)
            let readX = valueRight - textWidth(readText, readAttrs)
            drawFlipped("W", topLeft: NSPoint(x: letterX, y: 9.6), attributes: transferLabelAttributes)
            drawFlipped(writeText, topLeft: NSPoint(x: writeX, y: 9.6), attributes: writeAttrs)
            drawFlipped("R", topLeft: NSPoint(x: letterX, y: 0.2), attributes: transferLabelAttributes)
            drawFlipped(readText, topLeft: NSPoint(x: readX, y: 0.2), attributes: readAttrs)
            return true
        }
        image.isTemplate = true
        return image
    }

    // MARK: - SF Symbol (shared box)

    /// An SF Symbol normalized into the same optical envelope the
    /// hand-drawn glyphs use. Raw `NSImage(systemSymbolName:)` sizes
    /// each symbol to its own natural metrics — sun.max.fill inks at
    /// ~13.4pt tall at 13pt while cloud.fill inks at ~9.3 — so the
    /// weather icon used to change visual weight with the condition.
    /// Here the symbol's ink bounding box is measured once and scaled
    /// to a fixed ink height (capped by width), centered by its ink.
    static func makeSymbol(_ name: String, pointSize: CGFloat = 13) -> NSImage {
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .medium)
        guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        else {
            return NSImage()
        }
        let ink = inkBounds(of: symbol) ?? NSRect(origin: .zero, size: symbol.size)
        // 14pt lands the sun/moon at a rendered ~13.4pt ink — what the
        // un-normalized rendering produced — matching the CPU and GPU
        // glyphs. NSSymbolImageRep scales slightly nonlinearly, so
        // the rendered result runs ~5% under the target. The width cap
        // keeps flat shapes like cloud.fill inside the box.
        let targetInkHeight: CGFloat = 14
        let maxInkWidth: CGFloat = 15.5
        let scale = min(targetInkHeight / ink.height, maxInkWidth / ink.width)
        let width = edgeMargin + iconBox + edgeMargin
        let image = NSImage(size: NSSize(width: width, height: height), flipped: false) { _ in
            symbol.draw(in: NSRect(
                x: width / 2 - ink.midX * scale,
                y: height / 2 - ink.midY * scale,
                width: symbol.size.width * scale,
                height: symbol.size.height * scale,
            ))
            return true
        }
        image.isTemplate = true
        return image
    }

    /// The pixel bounding box of a symbol's ink in its own (y-up)
    /// coordinate space, measured by rasterizing at 2x.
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
        image.draw(in: NSRect(x: 0, y: 0, width: CGFloat(w), height: CGFloat(h)))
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
        // Bitmap row 0 is the image's top edge; convert to y-up points.
        return NSRect(
            x: CGFloat(minX) / scale,
            y: CGFloat(h - maxY - 1) / scale,
            width: CGFloat(maxX - minX + 1) / scale,
            height: CGFloat(maxY - minY + 1) / scale,
        )
    }

    // MARK: - Composite layout

    /// Icon on the left, optional caption over the value on the right. The image
    /// width follows `valueWidthReference` (the widest value the module
    /// can show), not the current value: with monospaced digits the
    /// value's width changes with its length, and hugging it would make
    /// the status item — and everything to its left — jump every time a
    /// reading crosses 9%→10%. Both text lines are centered in that
    /// reserved column: left-aligning a short value ("7%" in a "100%"
    /// column) parks all the slack on the right, where it reads as a
    /// wider gap to the next module; centering splits it evenly.
    private static func makeLabeled(
        caption: String?,
        value: String,
        valueWidthReference: String,
        drawIcon: @escaping (NSRect) -> Void,
    ) -> NSImage {
        let valueAttrs = valueAttributes(size: caption == nil ? 11 : 9.5, dimmed: false)
        let columnWidth = textWidth(valueWidthReference, valueAttrs)
        let width = edgeMargin + iconBox + gap + columnWidth + edgeMargin
        let image = NSImage(size: NSSize(width: width, height: height), flipped: false) { _ in
            let iconRect = NSRect(
                x: edgeMargin,
                y: (height - iconBox) / 2,
                width: iconBox,
                height: iconBox,
            )
            drawIcon(iconRect)

            let textX = edgeMargin + iconBox + gap
            // Clamped at 0: a value wider than the reference (shouldn't
            // happen) stays left-aligned instead of clipping the icon.
            let valueX = textX + max(0, (columnWidth - textWidth(value, valueAttrs)) / 2)
            let valueY: CGFloat
            if let caption {
                let captionX = textX + max(0, (columnWidth - textWidth(caption, captionAttributes)) / 2)
                drawFlipped(caption, topLeft: NSPoint(x: captionX, y: 10.2), attributes: captionAttributes)
                valueY = 0.2
            } else {
                valueY = (height - (value as NSString).size(withAttributes: valueAttrs).height) / 2
            }
            drawFlipped(value, topLeft: NSPoint(x: valueX, y: valueY), attributes: valueAttrs)
            return true
        }
        image.isTemplate = true
        return image
    }

    // MARK: - Drawing helpers

    private static let captionAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 6, weight: .bold),
        .foregroundColor: NSColor.black.withAlphaComponent(0.6),
        .kern: 0.6,
    ]

    private static let transferLabelAttributes = valueAttributes(size: 8.5, dimmed: false)

    /// Keep the item width stable across short and long readings, even
    /// when rounding produces four digits just below the next unit.
    private static let transferValueWidth = textWidth("1024M", transferLabelAttributes)

    private static func transferValueAttributes(_ rate: Double?) -> [NSAttributedString.Key: Any] {
        valueAttributes(size: 8.5, dimmed: (rate ?? 0) < 1024)
    }

    private static func valueAttributes(size: CGFloat, dimmed: Bool) -> [NSAttributedString.Key: Any] {
        [
            .font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: .medium),
            .foregroundColor: NSColor.black.withAlphaComponent(dimmed ? 0.52 : 1),
        ]
    }

    private static func textWidth(_ text: String, _ attributes: [NSAttributedString.Key: Any]) -> CGFloat {
        ceil((text as NSString).size(withAttributes: attributes).width)
    }

    /// Draws a single text line. AppKit's NSString drawing auto-adjusts
    /// for the context's flipped state (and ignores manual CTM flips),
    /// so no transform is applied here. In our y-up image the given
    /// point is the line's bottom-left origin — text extends upward.
    private static func drawFlipped(
        _ text: String,
        topLeft: NSPoint,
        attributes: [NSAttributedString.Key: Any],
    ) {
        (text as NSString).draw(at: topLeft, withAttributes: attributes)
    }
}
