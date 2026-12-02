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

    /// Lightweight stability probe used between wheel steps. It only compares
    /// identical coordinates, avoiding the full displacement search until a
    /// frame is actually ready to be appended.
    static func stationaryDifference(previous: CGImage, current: CGImage) throws -> Double {
        try FrameAligner.stationaryDifference(
            previous: FramePyramid(image: previous),
            current: FramePyramid(image: current),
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
    func append(
        _ frame: CGImage,
        expectedShift: Int? = nil,
        stabilityReference: CGImage? = nil,
    ) throws -> AppendResult {
        let size = CGSize(width: frame.width, height: frame.height)
        if let expectedSize, expectedSize != size {
            throw StitchError.inconsistentFrameSize
        }
        guard frame.width > 0, frame.height > 0 else {
            throw StitchError.analysisFailed
        }
        frameCount += 1
        let current = try FramePyramid(image: frame, stabilityReference: stabilityReference)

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
        // The controller keeps its stitcher for the app's lifetime. Do not
        // retain every source strip after the output has been rendered: the
        // clipboard/save panel now owns the only full-length pixel storage.
        reset()
        return image
    }

    /// Releases all full-frame and strip storage on cancellation/failure too.
    /// Alignment retries deliberately keep `previous`, so cleanup must be an
    /// explicit session boundary rather than an automatic error side effect.
    func reset() {
        parts.removeAll(keepingCapacity: false)
        previous = nil
        expectedSize = nil
        totalHeight = 0
        frameCount = 0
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
    let stabilityMask: [Bool]?

    init(image: CGImage, stabilityReference: CGImage? = nil) throws {
        let width = min(64, image.width)
        guard let fine = LuminanceImage(
            image: image,
            width: width,
            height: image.height,
        ) else {
            throw LongImageStitcher.StitchError.analysisFailed
        }
        self.fine = fine
        if let stabilityReference,
           stabilityReference.width == image.width,
           stabilityReference.height == image.height,
           let reference = LuminanceImage(
               image: stabilityReference,
               width: width,
               height: image.height,
           )
        {
            stabilityMask = Self.makeStabilityMask(current: fine, reference: reference)
        } else {
            stabilityMask = nil
        }
    }

    /// The reference is a near-stationary sample of the SAME viewport. Pixels
    /// changing between it and the final sample are animations/caret/refresh
    /// artifacts, not evidence about document displacement. Dilating by one
    /// reduced pixel covers edges moving between sampling phases.
    private static func makeStabilityMask(
        current: LuminanceImage,
        reference: LuminanceImage,
    ) -> [Bool]? {
        guard current.width == reference.width, current.height == reference.height else { return nil }
        var mask = [Bool](repeating: false, count: current.pixels.count)
        var hasChanges = false
        for index in current.pixels.indices
            where abs(Int(current.pixels[index]) - Int(reference.pixels[index])) >= 12
        {
            mask[index] = true
            hasChanges = true
        }
        guard hasChanges else { return nil }
        var dilated = mask
        for row in 0 ..< current.height {
            for column in 0 ..< current.width where mask[row * current.width + column] {
                for dy in -1 ... 1 {
                    let targetRow = row + dy
                    guard targetRow >= 0, targetRow < current.height else { continue }
                    for dx in -1 ... 1 {
                        let targetColumn = column + dx
                        if targetColumn >= 0, targetColumn < current.width {
                            dilated[targetRow * current.width + targetColumn] = true
                        }
                    }
                }
            }
        }
        return dilated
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

    static func stationaryDifference(
        previous: FramePyramid,
        current: FramePyramid,
    ) throws -> Double {
        let previous = previous.fine
        let current = current.fine
        guard previous.width == current.width, previous.height == current.height else {
            throw LongImageStitcher.StitchError.inconsistentFrameSize
        }
        return difference(previous: previous, current: current, shift: 0, mask: nil)
    }

    static func diagnose(
        previous: FramePyramid,
        current: FramePyramid,
        expectedShift: Int? = nil,
    ) throws -> LongImageStitcher.AlignmentDiagnostic {
        let stabilityMask = current.stabilityMask
        let previous = previous.fine
        let current = current.fine
        guard previous.width == current.width, previous.height == current.height else {
            throw LongImageStitcher.StitchError.inconsistentFrameSize
        }

        let stationaryScore = difference(
            previous: previous,
            current: current,
            shift: 0,
            mask: stabilityMask,
        )
        if stationaryScore <= 0.0015 {
            return .init(
                bestShift: 0,
                bestScore: stationaryScore,
                secondBest: .infinity,
                stationaryScore: stationaryScore,
                confident: true,
            )
        }

        let fixedTop: Int
        let fixedBottom: Int
        if stationaryScore > 0.01 {
            fixedTop = fixedBandSize(previous: previous, current: current, top: true)
            fixedBottom = fixedBandSize(previous: previous, current: current, top: false)
        } else {
            fixedTop = 0
            fixedBottom = 0
        }

        let minimumOverlap = max(6, Int((Double(previous.height) * 0.2).rounded(.down)))
        let maximumShift = previous.height - minimumOverlap
        guard maximumShift >= 1 else {
            throw LongImageStitcher.StitchError.alignmentFailed
        }

        // Evaluate each displacement once. The previous implementation
        // searched for the best score and then recomputed every candidate to
        // find the runner-up, doubling the dominant CPU cost of long capture.
        var scores = [Double](repeating: .infinity, count: maximumShift + 1)
        scores[0] = stationaryScore
        for shift in 1 ... maximumShift {
            scores[shift] = difference(
                previous: previous,
                current: current,
                shift: shift,
                mask: stabilityMask,
                fixedTop: fixedTop,
                fixedBottom: fixedBottom,
            )
        }
        var bestShift = 0
        // Keep zero as a candidate even when a cursor/scrollbar makes the
        // stationary frame slightly different. Otherwise the matcher is
        // forced to invent movement at the bottom of the page.
        var bestScore = stationaryScore
        for shift in 1 ... maximumShift where scores[shift] < bestScore {
            bestScore = scores[shift]
            bestShift = shift
        }
        // The wheel delta is not an alignment by itself, but it is useful
        // independent evidence when animation makes two offsets nearly tied.
        // Only the requested offset (plus pixel rounding) gets this tie-break;
        // an actually scaled/clamped wheel step can still win everywhere else.
        var expectedTieTolerance: Double?
        if let expectedShift, expectedShift > 0, expectedShift <= maximumShift {
            let lowerBound = max(1, expectedShift - 2)
            let upperBound = min(maximumShift, expectedShift + 2)
            var expectedBestShift = expectedShift
            for shift in lowerBound ... upperBound where scores[shift] < scores[expectedBestShift] {
                expectedBestShift = shift
            }
            let expectedBestScore = scores[expectedBestShift]
            let tieTolerance = max(0.0005, bestScore * 0.2)
            if expectedBestScore <= bestScore + tieTolerance {
                expectedTieTolerance = max(tieTolerance, expectedBestScore * 0.2)
                bestScore = expectedBestScore
                bestShift = expectedBestShift
            }
        }
        var secondBest = Double.infinity
        for shift in 1 ... maximumShift where abs(shift - bestShift) > 2 {
            secondBest = min(secondBest, scores[shift])
        }
        if let expectedTieTolerance {
            // The wheel prior resolves this small animation/phase-tied group.
            // Measure separation from a distinct alignment instead. If the
            // whole page is periodic there is no separated candidate; keeping
            // the equal runner-up then correctly rejects the expected offset.
            var separatedBest = Double.infinity
            for shift in 1 ... maximumShift
                where abs(shift - bestShift) > 2 && scores[shift] > bestScore + expectedTieTolerance
            {
                separatedBest = min(separatedBest, scores[shift])
            }
            if separatedBest.isFinite {
                secondBest = separatedBest
            }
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
        // without the wheel prior.
        let strongAbsoluteMatch = bestScore <= 0.008
            && secondBest > bestScore + max(0.00005, bestScore * 0.01)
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

    /// Detect viewport-fixed headers/footers by their identical coordinates
    /// in two scrolled frames. The cap prevents mostly-stationary dynamic pages
    /// from being interpreted as one giant fixed region.
    private static func fixedBandSize(
        previous: LuminanceImage,
        current: LuminanceImage,
        top: Bool,
    ) -> Int {
        let maximum = previous.height / 4
        var size = 0
        while size < maximum {
            let row = top ? size : previous.height - 1 - size
            if !rowsMatch(previous: previous, current: current, row: row) {
                break
            }
            size += 1
        }
        return size >= max(4, previous.height / 100) ? size : 0
    }

    private static func rowsMatch(
        previous: LuminanceImage,
        current: LuminanceImage,
        row: Int,
    ) -> Bool {
        var error = 0
        for column in 0 ..< previous.width {
            let index = row * previous.width + column
            error += abs(Int(previous.pixels[index]) - Int(current.pixels[index]))
        }
        return Double(error) / Double(previous.width * 255) <= 0.01
    }

    /// Mean absolute luminance error in 0...1 over the overlapping region.
    /// At most 128 rows are sampled per candidate displacement.
    private static func difference(
        previous: LuminanceImage,
        current: LuminanceImage,
        shift: Int,
        mask: [Bool]?,
        fixedTop: Int = 0,
        fixedBottom: Int = 0,
    ) -> Double {
        let overlap = previous.height - shift
        guard overlap > 0 else { return 1 }
        let rowStep = max(1, overlap / 128)
        var error = 0
        var count = 0
        previous.pixels.withUnsafeBufferPointer { previousPixels in
            current.pixels.withUnsafeBufferPointer { currentPixels in
                for row in stride(from: 0, to: overlap, by: rowStep) {
                    guard row >= fixedTop, row < current.height - fixedBottom else { continue }
                    let sourceRow = row + shift
                    guard sourceRow >= fixedTop, sourceRow < previous.height - fixedBottom else {
                        continue
                    }
                    let previousRow = sourceRow * previous.width
                    let currentRow = row * current.width
                    for column in 0 ..< previous.width {
                        let currentIndex = currentRow + column
                        if let mask, mask[currentIndex] {
                            continue
                        }
                        error += abs(Int(previousPixels[previousRow + column])
                            - Int(currentPixels[currentIndex]))
                        count += 1
                    }
                }
            }
        }
        let sampledRows = (overlap + rowStep - 1) / rowStep
        guard count >= sampledRows * previous.width / 10 else { return 1 }
        return Double(error) / Double(max(count * 255, 1))
    }
}
