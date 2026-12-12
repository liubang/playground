import Accelerate
import CoreGraphics
import Foundation

/// A Vision-ready bitmap plus the transform needed to return normalized
/// observation boxes to the original screenshot. Keeping that transform
/// beside the image prevents padding from leaking into exported boxes.
struct OcrPreparedImage: @unchecked Sendable {
    let image: CGImage
    let upscaleFactor: CGFloat
    let contentRect: CGRect

    func mapBoxToSource(_ box: CGRect) -> CGRect {
        let width = max(0.0001, contentRect.width)
        let height = max(0.0001, contentRect.height)
        let minX = min(1, max(0, (box.minX - contentRect.minX) / width))
        let minY = min(1, max(0, (box.minY - contentRect.minY) / height))
        let maxX = min(1, max(minX, (box.maxX - contentRect.minX) / width))
        let maxY = min(1, max(minY, (box.maxY - contentRect.minY) / height))
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }
}

/// Native OCR preprocessing: adaptive bicubic upscaling, median border
/// padding, and a gentle vImage sharpen. No model or network is involved.
enum OcrImagePreprocessor {
    private static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    static func prepare(_ source: CGImage) -> OcrPreparedImage {
        guard source.width >= 4, source.height >= 4 else { return identity(source) }
        let longSide = max(source.width, source.height)
        let shortSide = min(source.width, source.height)
        let desiredScale: CGFloat = if shortSide < 90 || longSide < 420 {
            2.5
        } else if shortSide < 280 || longSide < 1100 {
            2
        } else if longSide < 1700 {
            1.5
        } else {
            1
        }
        let scale = min(desiredScale, max(1, 2400 / CGFloat(longSide)))
        let scaledWidth = max(source.width, Int((CGFloat(source.width) * scale).rounded()))
        let scaledHeight = max(source.height, Int((CGFloat(source.height) * scale).rounded()))
        let padding = min(32, max(16, Int((CGFloat(min(scaledWidth, scaledHeight)) * 0.08).rounded())))
        // Large, unscaled tall screenshots regress with horizontal padding
        // in Vision; vertical-only padding is both safer and sufficient.
        let padX = scale <= 1.05 && source.height >= source.width * 2 ? 0 : padding
        let padY = padding
        let width = scaledWidth + padX * 2
        let height = scaledHeight + padY * 2
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
        ) else { return identity(source) }

        let background = borderBackground(of: source)
        context.setFillColor(CGColor(srgbRed: background.r, green: background.g, blue: background.b, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        context.draw(source, in: CGRect(x: padX, y: padY, width: scaledWidth, height: scaledHeight))
        let contentRect = CGRect(
            x: CGFloat(padX) / CGFloat(width),
            y: CGFloat(padY) / CGFloat(height),
            width: CGFloat(scaledWidth) / CGFloat(width),
            height: CGFloat(scaledHeight) / CGFloat(height),
        )
        let image = scale > 1.05 ? sharpen(context, width: width, height: height) : nil
        guard let output = image ?? context.makeImage() else { return identity(source) }
        return OcrPreparedImage(image: output, upscaleFactor: scale, contentRect: contentRect)
    }

    private static func identity(_ source: CGImage) -> OcrPreparedImage {
        OcrPreparedImage(image: source, upscaleFactor: 1, contentRect: CGRect(x: 0, y: 0, width: 1, height: 1))
    }

    private static func borderBackground(of image: CGImage) -> (r: CGFloat, g: CGFloat, b: CGFloat) {
        let width = image.width
        let height = image.height
        guard let context = CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width * 4, space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
        ) else { return (1, 1, 1) }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let bytes = context.data?.assumingMemoryBound(to: UInt8.self) else { return (1, 1, 1) }
        var red: [Int] = []
        var green: [Int] = []
        var blue: [Int] = []
        red.reserveCapacity(32)
        green.reserveCapacity(32)
        blue.reserveCapacity(32)
        for index in 0 ..< 8 {
            let x = (width - 1) * index / 7
            let y = (height - 1) * index / 7
            for (px, py) in [(x, 0), (x, height - 1), (0, y), (width - 1, y)] {
                let offset = (py * width + px) * 4
                red.append(Int(bytes[offset]))
                green.append(Int(bytes[offset + 1]))
                blue.append(Int(bytes[offset + 2]))
            }
        }
        red.sort()
        green.sort()
        blue.sort()
        return (CGFloat(red[16]) / 255, CGFloat(green[16]) / 255, CGFloat(blue[16]) / 255)
    }

    private static func sharpen(_ context: CGContext, width: Int, height: Int) -> CGImage? {
        guard let source = context.data else { return nil }
        let rowBytes = context.bytesPerRow
        var output = [UInt8](repeating: 255, count: rowBytes * height)
        var kernel: [Int16] = [0, -1, 0, -1, 12, -1, 0, -1, 0]
        let error = output.withUnsafeMutableBytes { destination -> vImage_Error in
            guard let base = destination.baseAddress else { return kvImageNullPointerArgument }
            var sourceBuffer = vImage_Buffer(
                data: source, height: vImagePixelCount(height),
                width: vImagePixelCount(width), rowBytes: rowBytes,
            )
            var destinationBuffer = vImage_Buffer(
                data: base, height: vImagePixelCount(height),
                width: vImagePixelCount(width), rowBytes: rowBytes,
            )
            return vImageConvolve_ARGB8888(
                &sourceBuffer, &destinationBuffer, nil, 0, 0, &kernel, 3, 3, 8, nil,
                vImage_Flags(kvImageEdgeExtend),
            )
        }
        guard error == kvImageNoError, let provider = CGDataProvider(data: Data(output) as CFData) else {
            return nil
        }
        return CGImage(
            width: width, height: height,
            bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: rowBytes,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent,
        )
    }
}
