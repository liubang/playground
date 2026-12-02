import AppKit

/// Incrementally stitches top-to-bottom viewport captures into one long image.
///
/// The injected scroll delta is deliberately NOT an input: wheel acceleration,
/// smooth scrolling and rubber-banding make it unreliable. Every pair of frames
/// is aligned from its pixels instead. Full frames are reduced to standalone
/// newly-visible strips immediately, so a crop cannot accidentally retain its
/// (potentially very large) source screenshot.
actor LongImageStitcher {
    struct Limits: Sendable {
        var maximumHeight = 32768
        var maximumDecodedBytes = 512 * 1024 * 1024

        static let `default` = Limits()
    }

    enum AppendResult: Equatable, Sendable {
        case started(totalHeight: Int)
        case appended(newPixelHeight: Int, totalHeight: Int)
        case unchanged
    }

    struct AlignmentDiagnostic: Sendable {
        let bestShift: Int
        let bestScore: Double
        let secondBest: Double
        let stationaryScore: Double
        let confident: Bool
    }

    /// Exposes the exact matcher measurements to the isolated E2E driver.
    /// Production capture never calls this separately from append().
    static func diagnoseAlignment(
        previous: CGImage,
        current: CGImage,
        expectedShift: Int? = nil,
    ) throws -> AlignmentDiagnostic {
        try FrameAligner.diagnose(
            previous: FramePyramid(image: previous),
            current: FramePyramid(image: current),
            expectedShift: expectedShift,
        )
    }

    enum StitchError: Error, Equatable {
        case inconsistentFrameSize
        case analysisFailed
        case alignmentFailed
        case outputLimitExceeded
        case noFrames
        case renderingFailed
    }

    private let limits: Limits
    private var parts: [CGImage] = []
    private var previous: FramePyramid?
    private var expectedSize: CGSize?
    private(set) var totalHeight = 0
    private(set) var frameCount = 0

    init(limits: Limits = .default) {
        self.limits = limits
    }

    @discardableResult
    func append(_ frame: CGImage, expectedShift: Int? = nil) throws -> AppendResult {
        let size = CGSize(width: frame.width, height: frame.height)
        if let expectedSize, expectedSize != size {
            throw StitchError.inconsistentFrameSize
        }
        guard frame.width > 0, frame.height > 0 else {
            throw StitchError.analysisFailed
        }
        frameCount += 1
        let current = try FramePyramid(image: frame)

        guard let previous else {
            try checkOutputLimit(width: frame.width, height: frame.height)
            expectedSize = size
            parts.append(frame)
            totalHeight = frame.height
            previous = current
            return .started(totalHeight: totalHeight)
        }

        let alignment = try FrameAligner.align(
            previous: previous,
            current: current,
            expectedShift: expectedShift,
        )
        guard alignment > 0 else {
            self.previous = current
            return .unchanged
        }

        let newHeight = alignment
        let outputHeight = totalHeight + newHeight
        try checkOutputLimit(width: frame.width, height: outputHeight)
        let crop = CGRect(
            x: 0,
            y: frame.height - newHeight,
            width: frame.width,
            height: newHeight,
        )
        guard let strip = Self.isolatedCrop(of: frame, rect: crop) else {
            throw StitchError.renderingFailed
        }
        parts.append(strip)
        totalHeight = outputHeight
        self.previous = current
        return .appended(newPixelHeight: newHeight, totalHeight: totalHeight)
    }

    func finish() throws -> CGImage {
        guard let first = parts.first, let expectedSize else {
            throw StitchError.noFrames
        }
        guard let context = BitmapContext.make(
            width: Int(expectedSize.width),
            height: totalHeight,
            colorSpace: first.colorSpace,
        ) else {
            throw StitchError.renderingFailed
        }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        var top = totalHeight
        for part in parts {
            top -= part.height
            let destination = CGRect(x: 0, y: top, width: part.width, height: part.height)
            NSImage(cgImage: part, size: destination.size).draw(in: destination)
        }
        NSGraphicsContext.restoreGraphicsState()
        guard let image = context.makeImage() else {
            throw StitchError.renderingFailed
        }
        return image
    }

    private func checkOutputLimit(width: Int, height: Int) throws {
        guard height <= limits.maximumHeight else {
            throw StitchError.outputLimitExceeded
        }
        let (pixels, overflow) = width.multipliedReportingOverflow(by: height)
        let (bytes, byteOverflow) = pixels.multipliedReportingOverflow(by: 4)
        guard !overflow, !byteOverflow, bytes <= limits.maximumDecodedBytes else {
            throw StitchError.outputLimitExceeded
        }
    }

    /// CGImage.cropping may share/retain the original storage. Redrawing the
    /// strip gives it independent storage so only the first viewport and the
    /// narrow appended strips stay alive for the duration of the session.
    private static func isolatedCrop(of image: CGImage, rect: CGRect) -> CGImage? {
        guard let crop = image.cropping(to: rect),
              let context = BitmapContext.make(
                  width: crop.width,
                  height: crop.height,
                  colorSpace: image.colorSpace,
              )
        else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        let destination = CGRect(x: 0, y: 0, width: crop.width, height: crop.height)
        NSImage(cgImage: crop, size: destination.size).draw(in: destination)
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage()
    }
}

/// Horizontal reduction only. Keeping the original vertical resolution is
/// essential: independently resizing two scrolled text frames changes their
/// sampling phase and can make the true overlap look unrelated.
private struct FramePyramid {
    let fine: LuminanceImage

    init(image: CGImage) throws {
        guard let fine = LuminanceImage(
            image: image,
            width: min(96, image.width),
            height: image.height,
        ) else {
            throw LongImageStitcher.StitchError.analysisFailed
        }
        self.fine = fine
    }
}

private struct LuminanceImage {
    let width: Int
    let height: Int
    let pixels: [UInt8]

    init?(image: CGImage, width: Int, height: Int) {
        guard width > 0, height > 0,
              let context = CGContext(
                  data: nil,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: CGColorSpaceCreateDeviceGray(),
                  bitmapInfo: CGImageAlphaInfo.none.rawValue,
              )
        else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let data = context.data else { return nil }
        let buffer = data.bindMemory(to: UInt8.self, capacity: width * height)
        self.width = width
        self.height = height
        pixels = Array(UnsafeBufferPointer(start: buffer, count: width * height))
    }
}

private enum FrameAligner {
    /// Returns the vertical content displacement in ORIGINAL pixels. Zero
    /// means no movement; positive `d` means A[d...] aligns with B[0...],
    /// leaving exactly `d` new pixels at B's bottom.
    static func align(
        previous: FramePyramid,
        current: FramePyramid,
        expectedShift: Int? = nil,
    ) throws -> Int {
        let diagnostic = try diagnose(
            previous: previous,
            current: current,
            expectedShift: expectedShift,
        )
        if !diagnostic.confident {
            NSLog(String(
                format: "AuraShot: stitch rejected %dx%d shift=%d score=%.5f second=%.5f margin=%.5f",
                previous.fine.width, previous.fine.height, diagnostic.bestShift,
                diagnostic.bestScore, diagnostic.secondBest,
                diagnostic.secondBest - diagnostic.bestScore,
            ))
            throw LongImageStitcher.StitchError.alignmentFailed
        }
        return diagnostic.bestShift
    }

    static func diagnose(
        previous: FramePyramid,
        current: FramePyramid,
        expectedShift: Int? = nil,
    ) throws -> LongImageStitcher.AlignmentDiagnostic {
        let previous = previous.fine
        let current = current.fine
        guard previous.width == current.width, previous.height == current.height else {
            throw LongImageStitcher.StitchError.inconsistentFrameSize
        }

        let stationaryScore = difference(previous: previous, current: current, shift: 0)
        if stationaryScore <= 0.0015 {
            return .init(
                bestShift: 0,
                bestScore: stationaryScore,
                secondBest: .infinity,
                stationaryScore: stationaryScore,
                confident: true,
            )
        }

        let minimumOverlap = max(6, Int((Double(previous.height) * 0.2).rounded(.down)))
        let maximumShift = previous.height - minimumOverlap
        guard maximumShift >= 1 else {
            throw LongImageStitcher.StitchError.alignmentFailed
        }

        var bestShift = 0
        // Keep zero as a candidate even when a cursor/scrollbar makes the
        // stationary frame slightly different. Otherwise the matcher is
        // forced to invent movement at the bottom of the page.
        var bestScore = stationaryScore
        for shift in 1 ... maximumShift {
            let score = difference(previous: previous, current: current, shift: shift)
            if score < bestScore {
                bestScore = score
                bestShift = shift
            }
        }
        var secondBest = Double.infinity
        for shift in 1 ... maximumShift where abs(shift - bestShift) > 2 {
            secondBest = min(secondBest, difference(previous: previous, current: current, shift: shift))
        }

        // Flat/repeating pages often have many equally good alignments. A
        // confident result needs both low absolute error and separation from
        // unrelated offsets; guessing here produces convincing but corrupt
        // output, which is worse than stopping.
        let margin = secondBest - bestScore
        // Wheel acceleration makes the requested delta unsuitable as the
        // alignment itself, but it is useful independent evidence when text
        // rows make a runner-up score deceptively close. The pixels must still
        // match well and remain distinguishable; exactly periodic content
        // (best == second) is never accepted through this path.
        let expectedMatch = expectedShift.map { expected in
            expected > 0 && abs(bestShift - expected) <= max(24, expected / 2)
        } ?? false
        let expectedAssisted = expectedMatch
            && bestScore <= 0.025
            && secondBest > bestScore + max(0.0001, bestScore * 0.02)
        // A tiny absolute error with a clearly separated runner-up is safe
        // without the wheel prior. This especially covers the final, short
        // scroll before reaching the bottom of a document.
        let strongAbsoluteMatch = bestScore <= 0.004
            && secondBest > bestScore + max(0.0005, bestScore * 0.5)
        let confident = bestScore <= 0.08
            && (strongAbsoluteMatch
                || margin >= max(0.002, bestScore * 0.25)
                || expectedAssisted)
        return .init(
            bestShift: bestShift,
            bestScore: bestScore,
            secondBest: secondBest,
            stationaryScore: stationaryScore,
            confident: confident,
        )
    }

    /// Mean absolute luminance error in 0...1 over the overlapping region.
    /// At most 256 rows are sampled per candidate displacement.
    private static func difference(
        previous: LuminanceImage,
        current: LuminanceImage,
        shift: Int,
    ) -> Double {
        let overlap = previous.height - shift
        guard overlap > 0 else { return 1 }
        let rowStep = max(1, overlap / 256)
        var error = 0
        var count = 0
        for row in stride(from: 0, to: overlap, by: rowStep) {
            let previousRow = (row + shift) * previous.width
            let currentRow = row * current.width
            for column in 0 ..< previous.width {
                error += abs(Int(previous.pixels[previousRow + column]) - Int(current.pixels[currentRow + column]))
                count += 1
            }
        }
        return Double(error) / Double(max(count * 255, 1))
    }
}
