import AppKit
@testable import AuraShot
import XCTest

final class LongImageStitcherTests: XCTestCase {
    func testStitchesVariableSubsampledOffsetsWithoutSeams() async throws {
        let stitcher = LongImageStitcher()
        let viewportHeight = 600
        let offsets = [0, 173, 401]

        var result = try await stitcher.append(makeViewport(offset: offsets[0], height: viewportHeight))
        XCTAssertEqual(result, .started(totalHeight: viewportHeight))
        result = try await stitcher.append(makeViewport(offset: offsets[1], height: viewportHeight))
        XCTAssertEqual(result, .appended(newPixelHeight: 173, totalHeight: 773))
        result = try await stitcher.append(makeViewport(offset: offsets[2], height: viewportHeight))
        XCTAssertEqual(result, .appended(newPixelHeight: 228, totalHeight: 1001))

        let output = try await stitcher.finish()
        let expected = makeViewport(offset: 0, height: 1001)
        assertImageSamplesEqual(output, expected)
    }

    func testIdenticalFrameReportsNoMovementAndDoesNotGrowOutput() async throws {
        let stitcher = LongImageStitcher()
        let frame = makeViewport(offset: 40, height: 180)
        _ = try await stitcher.append(frame)
        let result = try await stitcher.append(frame)
        XCTAssertEqual(result, .unchanged)
        let output = try await stitcher.finish()
        XCTAssertEqual(output.height, frame.height)
    }

    func testRejectsAmbiguousRepeatedContent() async throws {
        let stitcher = LongImageStitcher()
        _ = try await stitcher.append(makeViewport(offset: 0, height: 180, period: 8))
        do {
            _ = try await stitcher.append(
                makeViewport(offset: 4, height: 180, period: 8),
                expectedShift: 8,
            )
            XCTFail("Periodic content must not be stitched at a guessed offset")
        } catch let error as LongImageStitcher.StitchError {
            XCTAssertEqual(error, .alignmentFailed)
        }
    }

    func testStitchesFixedHeaderWithMinorRenderingDifferences() async throws {
        let stitcher = LongImageStitcher()
        let viewportHeight = 600
        _ = try await stitcher.append(makeViewport(
            offset: 0,
            height: viewportHeight,
            fixedHeaderHeight: 64,
            renderingJitter: true,
        ))
        let result = try await stitcher.append(makeViewport(
            offset: 173,
            height: viewportHeight,
            fixedHeaderHeight: 64,
            renderingJitter: true,
        ))
        XCTAssertEqual(result, .appended(newPixelHeight: 173, totalHeight: 773))
    }

    func testUnchangedFrameWithMinorRenderingDifferenceDoesNotGrow() async throws {
        let stitcher = LongImageStitcher()
        _ = try await stitcher.append(makeViewport(
            offset: 40,
            height: 600,
            renderingJitter: true,
            renderingSalt: 0,
        ))
        let result = try await stitcher.append(makeViewport(
            offset: 40,
            height: 600,
            renderingJitter: true,
            renderingSalt: 1,
        ))
        XCTAssertEqual(result, .unchanged)
    }

    func testRejectsChangingViewportSize() async throws {
        let stitcher = LongImageStitcher()
        _ = try await stitcher.append(makeViewport(offset: 0, height: 180))
        do {
            _ = try await stitcher.append(makeViewport(offset: 30, height: 180, width: 100))
            XCTFail("A resized capture region cannot be appended safely")
        } catch let error as LongImageStitcher.StitchError {
            XCTAssertEqual(error, .inconsistentFrameSize)
        }
    }

    func testEnforcesOutputHeightLimitBeforeAppending() async throws {
        var limits = LongImageStitcher.Limits.default
        limits.maximumHeight = 200
        let stitcher = LongImageStitcher(limits: limits)
        _ = try await stitcher.append(makeViewport(offset: 0, height: 180))
        do {
            _ = try await stitcher.append(makeViewport(offset: 30, height: 180))
            XCTFail("The output limit should stop unbounded/infinite scrolling")
        } catch let error as LongImageStitcher.StitchError {
            XCTAssertEqual(error, .outputLimitExceeded)
        }
    }

    func testStitchesShortFinalOffsetBeforeBottom() async throws {
        let stitcher = LongImageStitcher()
        let viewportHeight = 600
        _ = try await stitcher.append(makeViewport(offset: 0, height: viewportHeight))
        _ = try await stitcher.append(makeViewport(offset: 400, height: viewportHeight))
        let result = try await stitcher.append(makeViewport(offset: 570, height: viewportHeight))
        XCTAssertEqual(result, .appended(newPixelHeight: 170, totalHeight: 1170))

        let output = try await stitcher.finish()
        assertImageSamplesEqual(output, makeViewport(offset: 0, height: 1170))
    }

    func testAcceptsStronglyMatchedClampedFinalWheelStep() async throws {
        let stitcher = LongImageStitcher()
        let viewportHeight = 600
        _ = try await stitcher.append(makeViewport(offset: 0, height: viewportHeight))
        _ = try await stitcher.append(
            makeViewport(offset: 400, height: viewportHeight),
            expectedShift: 452,
        )
        let result = try await stitcher.append(
            makeViewport(offset: 448, height: viewportHeight),
            expectedShift: 452,
        )
        XCTAssertEqual(result, .appended(newPixelHeight: 48, totalHeight: 1048))
        let output = try await stitcher.finish()
        assertImageSamplesEqual(output, makeViewport(offset: 0, height: 1048))
    }

    func testStabilityReferenceMasksLargeAnimatedRegion() async throws {
        let stitcher = LongImageStitcher()
        _ = try await stitcher.append(makeViewport(offset: 0, height: 600))
        let reference = makeViewport(offset: 173, height: 600, dynamicMarkerState: 1)
        let current = makeViewport(offset: 173, height: 600, dynamicMarkerState: 2)
        do {
            _ = try await stitcher.append(current)
            XCTFail("A large changing region must not be aligned by relaxed thresholds")
        } catch let error as LongImageStitcher.StitchError {
            XCTAssertEqual(error, .alignmentFailed)
        }

        let result = try await stitcher.append(current, stabilityReference: reference)
        XCTAssertEqual(result, .appended(newPixelHeight: 173, totalHeight: 773))
    }

    func testStationaryDifferenceSeparatesJitterFromMovement() throws {
        let first = makeViewport(offset: 40, height: 600, renderingJitter: true, renderingSalt: 0)
        let same = makeViewport(offset: 40, height: 600, renderingJitter: true, renderingSalt: 1)
        let moved = makeViewport(offset: 80, height: 600, renderingJitter: true, renderingSalt: 1)
        let stationary = try LongImageStitcher.stationaryDifference(previous: first, current: same)
        let movement = try LongImageStitcher.stationaryDifference(previous: first, current: moved)
        XCTAssertLessThanOrEqual(stationary, 0.01)
        XCTAssertGreaterThan(movement, 0.01)
    }

    func testResetReleasesFailedCaptureAndAllowsDifferentFrameSize() async throws {
        let stitcher = LongImageStitcher()
        _ = try await stitcher.append(makeViewport(offset: 0, height: 180))
        do {
            _ = try await stitcher.append(makeViewport(offset: 4, height: 180, period: 8))
            XCTFail("The ambiguous capture should fail before reset")
        } catch let error as LongImageStitcher.StitchError {
            XCTAssertEqual(error, .alignmentFailed)
        }

        await stitcher.reset()
        let next = makeViewport(offset: 0, height: 120, width: 100)
        let result = try await stitcher.append(next)
        XCTAssertEqual(result, .started(totalHeight: 120))
        let output = try await stitcher.finish()
        assertImageSamplesEqual(output, next)
    }

    func testStitcherCanStartANewCaptureAfterFinish() async throws {
        let stitcher = LongImageStitcher()
        _ = try await stitcher.append(makeViewport(offset: 0, height: 180))
        _ = try await stitcher.finish()

        let next = makeViewport(offset: 0, height: 120)
        let result = try await stitcher.append(next)
        XCTAssertEqual(result, .started(totalHeight: 120))
        let output = try await stitcher.finish()
        assertImageSamplesEqual(output, next)
    }
}

/// Generates a viewport into deterministic, vertically unique content. Every
/// row also has a moving marker, giving the matcher horizontal structure and
/// making these tests sensitive to cropping in the wrong direction.
private func makeViewport(
    offset: Int,
    height: Int,
    width: Int = 120,
    period: Int? = nil,
    fixedHeaderHeight: Int = 0,
    renderingJitter: Bool = false,
    renderingSalt: Int = 0,
    dynamicMarkerState: Int = 0,
) -> CGImage {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: space,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
    )!
    for row in 0 ..< height {
        let contentRow = row < fixedHeaderHeight ? row : offset + row
        let key = period.map { contentRow % $0 } ?? contentRow
        let jitter = renderingJitter
            ? CGFloat(((contentRow * 11 + offset * 7 + renderingSalt * 3) % 5) - 2) / 255
            : 0
        let components = [
            min(1, max(0, CGFloat((key * 53 + 17) % 251) / 250 + jitter)),
            min(1, max(0, CGFloat((key * 97 + 31) % 241) / 240 + jitter)),
            min(1, max(0, CGFloat((key * 151 + 63) % 239) / 238 + jitter)),
            1,
        ]
        context.setFillColor(CGColor(colorSpace: space, components: components)!)
        // CGContext is y-up; row zero in the generated viewport is the top.
        let quartzY = height - row - 1
        context.fill(CGRect(x: 0, y: quartzY, width: width, height: 1))
        let markerX = (key * 17) % max(width - 12, 1)
        context.setFillColor(CGColor(colorSpace: space, components: [1, 1, 1, 1])!)
        context.fill(CGRect(x: markerX, y: quartzY, width: 8, height: 1))
    }
    if dynamicMarkerState > 0 {
        let value: CGFloat = dynamicMarkerState == 1 ? 0.05 : 0.95
        context.setFillColor(CGColor(
            colorSpace: space,
            components: [value, value, value, 1],
        )!)
        // A large viewport-fixed animation occupies 400/600 rows. Its two
        // states differ only between the stability reference and final frame.
        context.fill(CGRect(x: 0, y: height - 500, width: width, height: 400))
    }
    return context.makeImage()!
}

private func assertImageSamplesEqual(
    _ actual: CGImage,
    _ expected: CGImage,
    file: StaticString = #filePath,
    line: UInt = #line,
) {
    XCTAssertEqual(actual.width, expected.width, file: file, line: line)
    XCTAssertEqual(actual.height, expected.height, file: file, line: line)
    guard actual.width == expected.width, actual.height == expected.height else { return }
    for row in stride(from: 0, to: actual.height, by: 7) {
        for column in [0, actual.width / 2, actual.width - 1] {
            let a = topDownPixel(of: actual, x: column, y: row)
            let b = topDownPixel(of: expected, x: column, y: row)
            XCTAssertLessThanOrEqual(abs(a.r - b.r), 1, "pixel \(column),\(row)", file: file, line: line)
            XCTAssertLessThanOrEqual(abs(a.g - b.g), 1, "pixel \(column),\(row)", file: file, line: line)
            XCTAssertLessThanOrEqual(abs(a.b - b.b), 1, "pixel \(column),\(row)", file: file, line: line)
        }
    }
}

private func topDownPixel(of image: CGImage, x: Int, y: Int) -> (r: Int, g: Int, b: Int) {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let context = CGContext(
        data: nil,
        width: image.width,
        height: image.height,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: space,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
    )!
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    let data = context.data!.assumingMemoryBound(to: UInt8.self)
    let offset = (y * image.width + x) * 4
    return (Int(data[offset]), Int(data[offset + 1]), Int(data[offset + 2]))
}
