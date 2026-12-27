#!/usr/bin/env bash
# Copyright (c) 2026 The Authors. All rights reserved.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#      https://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# generate_icon.sh — regenerate resources/AppIcon.icns for Loom (Swift).
#
# Direction A: Woven Diamond — two interlocking Everforest ribbons
# (sage green #A7C080 and aqua #7FBBB3) rotated ±45° and woven
# over-under at all four crossings over a deep Everforest pine-slate
# macOS squircle plate (82.4% Apple HIG safe-area footprint).
# Rendered at every iconset size via CoreGraphics, then packed with
# iconutil(1). Re-run after changing the artwork and commit AppIcon.icns.
set -euo pipefail
cd "$(dirname "$0")"

SWIFT_SRC="$(mktemp /tmp/loom_swift_icon_XXXXXX.swift)"
cleanup() {
    rm -f "${SWIFT_SRC}"
    rm -rf AppIcon.iconset
}
trap cleanup EXIT

cat >"${SWIFT_SRC}" <<'EOF'
import AppKit
import CoreGraphics
import SwiftUI

extension CGColor {
    static func srgb(_ hex: Int, alpha: CGFloat = 1.0) -> CGColor {
        let r = CGFloat((hex >> 16) & 0xFF) / 255.0
        let g = CGFloat((hex >> 8) & 0xFF) / 255.0
        let b = CGFloat(hex & 0xFF) / 255.0
        return CGColor(colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, components: [r, g, b, alpha])!
    }
}

/// Builds Apple's exact macOS continuous-curvature icon squircle inside `rect`.
func squirclePath(in rect: CGRect) -> CGPath {
    // Apple HIG macOS icon corner radius is 22.37% of the icon plate width with continuous G2 curvature.
    let radius = min(rect.width, rect.height) * 0.2237
    return RoundedRectangle(cornerRadius: radius, style: .continuous)
        .path(in: rect)
        .cgPath
}

/// Builds one rotated rounded-rectangle ribbon centerline and its filled stroke path.
func ribbonPaths(
    center: CGPoint,
    longAxis: CGFloat,
    shortAxis: CGFloat,
    cornerRadius: CGFloat,
    strokeWidth: CGFloat,
    angle: CGFloat,
) -> (centerline: CGPath, fill: CGPath) {
    let rect = CGRect(x: -longAxis * 0.5, y: -shortAxis * 0.5, width: longAxis, height: shortAxis)
    let base = CGPath(roundedRect: rect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
    var transform = CGAffineTransform(translationX: center.x, y: center.y).rotated(by: angle)
    let centerline = base.copy(using: &transform)!
    let fill = centerline.copy(strokingWithWidth: strokeWidth, lineCap: .round, lineJoin: .round, miterLimit: 4)
    return (centerline, fill)
}

func drawRibbon(
    in ctx: CGContext,
    centerline: CGPath,
    fillPath: CGPath,
    colors: [CGColor],
    start: CGPoint,
    end: CGPoint,
    strokeWidth: CGFloat,
    plateSize: CGFloat,
    smallTuning: Bool,
) {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let gradient = CGGradient(colorsSpace: cs, colors: colors as CFArray, locations: [0.0, 0.5, 1.0])!

    ctx.saveGState()
    ctx.addPath(fillPath)
    ctx.clip()
    ctx.drawLinearGradient(gradient, start: start, end: end, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])

    if !smallTuning {
        // Multi-step feathered satin sheen across the ribbon width (no hard inner stripe).
        ctx.saveGState()
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        for (ratio, alpha) in [(0.82, 0.025), (0.64, 0.032), (0.46, 0.035), (0.28, 0.032), (0.14, 0.022)] as [(CGFloat, CGFloat)] {
            ctx.addPath(centerline)
            ctx.setLineWidth(strokeWidth * ratio)
            ctx.setStrokeColor(CGColor.srgb(0xFFFFFF, alpha: alpha))
            ctx.strokePath()
        }
        ctx.restoreGState()

        // Crisp hairline top-edge bevel along the ribbon outline.
        ctx.saveGState()
        ctx.translateBy(x: 0, y: -plateSize * 0.0020)
        ctx.addPath(fillPath)
        ctx.setLineWidth(plateSize * 0.0040)
        ctx.setStrokeColor(CGColor.srgb(0xFFFFFF, alpha: 0.22))
        ctx.strokePath()
        ctx.restoreGState()

        // Subtle lower-edge shade for dimensional contrast against the dark plate.
        ctx.saveGState()
        ctx.translateBy(x: 0, y: plateSize * 0.0020)
        ctx.addPath(fillPath)
        ctx.setLineWidth(plateSize * 0.0040)
        ctx.setStrokeColor(CGColor.srgb(0x0B0F11, alpha: 0.24))
        ctx.strokePath()
        ctx.restoreGState()
    }
    ctx.restoreGState()
}

func drawIcon(size: Int) -> NSImage {
    let s = CGFloat(size)
    let smallTuning = size < 64
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!

    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .calibratedRGB, bytesPerRow: 0, bitsPerPixel: 0,
    ) else {
        fatalError("failed to allocate bitmap")
    }
    rep.size = NSSize(width: s, height: s)

    NSGraphicsContext.saveGraphicsState()
    guard let nsCtx = NSGraphicsContext(bitmapImageRep: rep) else {
        fatalError("failed to create graphics context")
    }
    NSGraphicsContext.current = nsCtx
    let ctx = nsCtx.cgContext
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high

    // Clear transparent canvas.
    ctx.clear(CGRect(x: 0, y: 0, width: s, height: s))

    // macOS HIG icon plate: 82.4% of canvas (slightly larger at tiny 16/32px for crispness).
    let plateRatio: CGFloat = smallTuning ? 0.88 : 0.824
    let plateSize = s * plateRatio
    let plateOrigin = (s - plateSize) * 0.5
    let plateRect = CGRect(x: plateOrigin, y: plateOrigin, width: plateSize, height: plateSize)
    let plate = squirclePath(in: plateRect)

    // 1. Soft macOS ambient drop shadow behind the squircle plate.
    if !smallTuning {
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.015), blur: s * 0.028, color: CGColor.srgb(0x000000, alpha: 0.36))
        ctx.addPath(plate)
        ctx.setFillColor(CGColor.srgb(0x1B2124, alpha: 1.0))
        ctx.fillPath()
        ctx.restoreGState()
    }

    // 2. Plate Everforest dark pine-slate gradient + subtle top sheen + soft aqua-green ambient aura.
    ctx.saveGState()
    ctx.addPath(plate)
    ctx.clip()

    let bgGrad = CGGradient(
        colorsSpace: cs,
        colors: [CGColor.srgb(0x2E383E), CGColor.srgb(0x22292D), CGColor.srgb(0x171C1F)] as CFArray,
        locations: [0.0, 0.52, 1.0],
    )!
    ctx.drawLinearGradient(
        bgGrad,
        start: CGPoint(x: plateRect.midX, y: plateRect.maxY),
        end: CGPoint(x: plateRect.midX, y: plateRect.minY),
        options: [],
    )

    // Faint radial glow behind the woven diamond.
    let aura = CGGradient(
        colorsSpace: cs,
        colors: [CGColor.srgb(0x7FBBB3, alpha: 0.14), CGColor.srgb(0xA7C080, alpha: 0.05), CGColor.srgb(0x1E2326, alpha: 0.0)] as CFArray,
        locations: [0.0, 0.45, 1.0],
    )!
    let center = CGPoint(x: plateRect.midX, y: plateRect.midY)
    ctx.drawRadialGradient(
        aura,
        startCenter: center, startRadius: 0,
        endCenter: center, endRadius: plateSize * 0.48,
        options: [],
    )

    // Subtle top overhead sheen.
    let sheen = CGGradient(
        colorsSpace: cs,
        colors: [CGColor.srgb(0xFFFFFF, alpha: 0.08), CGColor.srgb(0xFFFFFF, alpha: 0.0)] as CFArray,
        locations: [0.0, 1.0],
    )!
    ctx.drawRadialGradient(
        sheen,
        startCenter: CGPoint(x: plateRect.midX, y: plateRect.maxY + plateSize * 0.12), startRadius: 0,
        endCenter: CGPoint(x: plateRect.midX, y: plateRect.maxY * 0.9), endRadius: plateSize * 0.65,
        options: [],
    )

    // 3. Woven Diamond geometry: two interlocking rounded-rectangle ribbons rotated ±45°.
    // Invariant: (longAxis - shortAxis) / 2 > strokeWidth AND (longAxis / 2 - cornerRadius) > (shortAxis / 2 + strokeWidth / 2)
    // so the two ribbons cleanly separate at every lobe and cross strictly on their straight perpendicular bands.
    let longAxis = plateSize * 0.57
    let shortAxis = plateSize * 0.36
    let cornerRadius = plateSize * 0.060
    let strokeWidth = plateSize * (smallTuning ? 0.078 : 0.066)

    let green = ribbonPaths(
        center: center, longAxis: longAxis, shortAxis: shortAxis,
        cornerRadius: cornerRadius, strokeWidth: strokeWidth, angle: .pi / 4,
    )
    let aqua = ribbonPaths(
        center: center, longAxis: longAxis, shortAxis: shortAxis,
        cornerRadius: cornerRadius, strokeWidth: strokeWidth, angle: -.pi / 4,
    )

    let greenColors = [CGColor.srgb(0xC2D99A), CGColor.srgb(0xA7C080), CGColor.srgb(0x769454)]
    let aquaColors = [CGColor.srgb(0xA6DFD5), CGColor.srgb(0x7FBBB3), CGColor.srgb(0x528983)]
    let gradStart = CGPoint(x: center.x - plateSize * 0.28, y: center.y + plateSize * 0.34)
    let gradEnd = CGPoint(x: center.x + plateSize * 0.28, y: center.y - plateSize * 0.34)

    // Plate-level soft drop shadow for both ribbons combined.
    if !smallTuning {
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -plateSize * 0.016), blur: plateSize * 0.036, color: CGColor.srgb(0x000000, alpha: 0.52))
        ctx.addPath(green.fill)
        ctx.addPath(aqua.fill)
        ctx.setFillColor(CGColor.srgb(0x161B1E, alpha: 1.0))
        ctx.fillPath()
        ctx.restoreGState()
    }

    // Pass 1: Draw full green ribbon.
    drawRibbon(
        in: ctx, centerline: green.centerline, fillPath: green.fill,
        colors: greenColors, start: gradStart, end: gradEnd,
        strokeWidth: strokeWidth, plateSize: plateSize, smallTuning: smallTuning,
    )

    // Pass 2: Cast aqua's ambient occlusion shadow strictly onto green at North & South crossings (aqua OVER green).
    let crossDist = shortAxis * 0.5 * sqrt(2.0)
    let crossRadius = strokeWidth * 1.05
    let northCross = CGPoint(x: center.x, y: center.y + crossDist)
    let southCross = CGPoint(x: center.x, y: center.y - crossDist)
    let eastCross = CGPoint(x: center.x + crossDist, y: center.y)
    let westCross = CGPoint(x: center.x - crossDist, y: center.y)

    if !smallTuning {
        for pt in [northCross, southCross] {
            ctx.saveGState()
            ctx.addEllipse(in: CGRect(x: pt.x - crossRadius, y: pt.y - crossRadius, width: crossRadius * 2, height: crossRadius * 2))
            ctx.clip()
            ctx.addPath(green.fill)
            ctx.clip()
            ctx.setShadow(offset: .zero, blur: plateSize * 0.028, color: CGColor.srgb(0x000000, alpha: 0.68))
            ctx.addPath(aqua.fill)
            ctx.setFillColor(CGColor.srgb(0x000000, alpha: 1.0))
            ctx.fillPath()
            ctx.restoreGState()
        }
    }

    // Draw full aqua ribbon.
    drawRibbon(
        in: ctx, centerline: aqua.centerline, fillPath: aqua.fill,
        colors: aquaColors, start: gradStart, end: gradEnd,
        strokeWidth: strokeWidth, plateSize: plateSize, smallTuning: smallTuning,
    )

    // Pass 3: True alternating over-under weave at East & West crossings (green OVER aqua).
    for pt in [eastCross, westCross] {
        ctx.saveGState()
        ctx.addEllipse(in: CGRect(x: pt.x - crossRadius, y: pt.y - crossRadius, width: crossRadius * 2, height: crossRadius * 2))
        ctx.clip()

        // Cast green's ambient occlusion shadow strictly onto aqua underneath.
        if !smallTuning {
            ctx.saveGState()
            ctx.addPath(aqua.fill)
            ctx.clip()
            ctx.setShadow(offset: .zero, blur: plateSize * 0.028, color: CGColor.srgb(0x000000, alpha: 0.68))
            ctx.addPath(green.fill)
            ctx.setFillColor(CGColor.srgb(0x000000, alpha: 1.0))
            ctx.fillPath()
            ctx.restoreGState()
        }

        drawRibbon(
            in: ctx, centerline: green.centerline, fillPath: green.fill,
            colors: greenColors, start: gradStart, end: gradEnd,
            strokeWidth: strokeWidth, plateSize: plateSize, smallTuning: smallTuning,
        )
        ctx.restoreGState()
    }

    // 4. Inner plate specular rim highlight (Apple hardware bevel feel).
    if !smallTuning {
        ctx.saveGState()
        let insetPlate = squirclePath(in: plateRect.insetBy(dx: plateSize * 0.004, dy: plateSize * 0.004))
        ctx.addPath(insetPlate)
        ctx.setLineWidth(plateSize * 0.008)
        ctx.replacePathWithStrokedPath()
        ctx.clip()
        let rimGrad = CGGradient(
            colorsSpace: cs,
            colors: [CGColor.srgb(0xFFFFFF, alpha: 0.16), CGColor.srgb(0xFFFFFF, alpha: 0.03)] as CFArray,
            locations: [0.0, 1.0],
        )!
        ctx.drawLinearGradient(
            rimGrad,
            start: CGPoint(x: plateRect.midX, y: plateRect.maxY),
            end: CGPoint(x: plateRect.midX, y: plateRect.minY),
            options: [],
        )
        ctx.restoreGState()
    }

    ctx.restoreGState()
    NSGraphicsContext.restoreGraphicsState()

    let image = NSImage(size: NSSize(width: s, height: s))
    image.addRepresentation(rep)
    return image
}

let specs: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]
for (name, px) in specs {
    let img = drawIcon(size: px)
    guard let rep = img.representations.first as? NSBitmapImageRep,
          let png = rep.representation(using: .png, properties: [:])
    else {
        fatalError("failed to render \(name)")
    }
    try png.write(to: URL(fileURLWithPath: "AppIcon.iconset/\(name)"))
}
if let rep = drawIcon(size: 1024).representations.first as? NSBitmapImageRep,
   let png = rep.representation(using: .png, properties: [:])
{
    try png.write(to: URL(fileURLWithPath: "AppIcon.preview.png"))
}
EOF

rm -rf AppIcon.iconset
mkdir -p AppIcon.iconset
swift "${SWIFT_SRC}"
iconutil -c icns AppIcon.iconset -o AppIcon.icns
echo "wrote $(pwd)/AppIcon.icns (+ AppIcon.preview.png)"
