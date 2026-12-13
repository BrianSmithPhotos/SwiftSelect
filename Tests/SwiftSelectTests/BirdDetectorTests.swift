import CoreGraphics
import ImageIO
import XCTest

@testable import SwiftSelectCore

final class BirdDetectorInputTests: XCTestCase {
    /// A 400x300 frame, red on top and blue below: the whole frame fills the square (nothing
    /// cropped), the top stays on top, and values are plain 0...1 planar RGB.
    func testWholeFrameSqueezedToPlanarUnitRGBTopFirst() throws {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 400, height: 300, bitsPerComponent: 8, bytesPerRow: 1600,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        // CGContext's y runs up, so the top half is y 150...300.
        context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 150, width: 400, height: 150))
        context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 400, height: 150))

        let array = try BirdDetectorInput.pixels(from: try XCTUnwrap(context.makeImage()))
        XCTAssertEqual(array.shape, [1, 3, 640, 640])
        let plane = 640 * 640
        let topLeft = 10 * 640 + 10
        let bottomRight = 630 * 640 + 630
        XCTAssertEqual(array[topLeft].floatValue, 1, accuracy: 1e-4)
        XCTAssertEqual(array[2 * plane + topLeft].floatValue, 0, accuracy: 1e-4)
        XCTAssertEqual(array[bottomRight].floatValue, 0, accuracy: 1e-4)
        XCTAssertEqual(array[2 * plane + bottomRight].floatValue, 1, accuracy: 1e-4)
    }
}

final class PILBilinearResamplerTests: XCTestCase {
    /// A 9x6 RGB gradient squeezed to 4x4: the expected bytes are Pillow's own
    /// `Image.resize((4, 4), Image.Resampling.BILINEAR)`. (On the full 3326x3326 San Rafael frame to
    /// 640x640 all 1,228,800 channel values matched Pillow too.)
    func testMatchesPillowBytes() {
        var rgba = [UInt8]()
        for y in 0..<6 {
            for x in 0..<9 {
                rgba += [UInt8((x * 29 + y * 7) % 256), UInt8((x * 13 + y * 41) % 256),
                         UInt8((255 - x * 23 - y * 11) % 256), 255]
            }
        }
        let pillow: [UInt8] = [27, 26, 232, 86, 52, 185, 152, 82, 133, 211, 108, 86, 36, 84, 216, 95, 110, 169,
                               161, 140, 117, 220, 166, 70, 47, 143, 201, 106, 169, 154, 172, 199, 102, 199, 193,
                               55, 56, 201, 185, 115, 188, 138, 181, 100, 86, 145, 87, 39]
        let resized = PILBilinearResampler.resize(rgba, width: 9, height: 6, to: 4)
        let rgb = (0..<16).flatMap { resized[$0 * 4..<$0 * 4 + 3] }
        XCTAssertEqual(rgb, pillow)
    }
}

final class BirdDetectorOutputTests: XCTestCase {
    func testKeepsBirdsAtOrAboveTheScoreBestFirstAsTopLeftBoxes() {
        let scores: [Float] = [0.75, 0.2, 0.9]
        let boxes: [Float] = [0.5, 0.5, 0.2, 0.4,
                              0.1, 0.1, 0.1, 0.1,
                              0.25, 0.75, 0.1, 0.1]
        let birds = BirdDetector.birds(scores: scores, boxes: boxes, minimumScore: 0.75)
        XCTAssertEqual(birds.map(\.score), [0.9, 0.75])
        XCTAssertEqual(birds[0].box.minX, 0.2, accuracy: 1e-6)
        XCTAssertEqual(birds[0].box.minY, 0.7, accuracy: 1e-6)
        XCTAssertEqual(birds[1].box.minX, 0.4, accuracy: 1e-6)
        XCTAssertEqual(birds[1].box.minY, 0.3, accuracy: 1e-6)
        XCTAssertEqual(birds[1].box.width, 0.2, accuracy: 1e-6)
        XCTAssertEqual(birds[1].box.height, 0.4, accuracy: 1e-6)
    }
}

/// End to end against the model `scripts/build-bird-detector-model.py` installs and the San Rafael
/// heron-and-egrets frame in the gitignored `samples/`; skips when either is missing. Expected
/// boxes are PyTorch's on the full-resolution frame (centre x, centre y, width, height).
final class BirdDetectorTileTests: XCTestCase {
    func testSquareFrameIsOneTile() {
        XCTAssertEqual(BirdDetector.tileRects(width: 3326, height: 3326), [CGRect(x: 0, y: 0, width: 3326, height: 3326)])
    }

    func testPortraitThreeByFourIsTwoOverlappingSquaresTopAndBottom() {
        XCTAssertEqual(BirdDetector.tileRects(width: 3888, height: 5184), [
            CGRect(x: 0, y: 0, width: 3888, height: 3888), CGRect(x: 0, y: 1296, width: 3888, height: 3888),
        ])
    }

    func testPanoramaGetsEnoughTilesToCoverIt() {
        XCTAssertEqual(BirdDetector.tileRects(width: 2500, height: 1000), [
            CGRect(x: 0, y: 0, width: 1000, height: 1000), CGRect(x: 750, y: 0, width: 1000, height: 1000),
            CGRect(x: 1500, y: 0, width: 1000, height: 1000),
        ])
    }

    func testTileBoxBecomesAFractionOfTheWholeFrame() {
        let box = BirdDetector.frameBox(
            CGRect(x: 0.5, y: 0.25, width: 0.1, height: 0.2),
            tile: CGRect(x: 0, y: 1296, width: 3888, height: 3888), width: 3888, height: 5184)
        XCTAssertEqual(box.minX, 0.5, accuracy: 1e-9)
        XCTAssertEqual(box.minY, (1296 + 972) / 5184.0, accuracy: 1e-9)
        XCTAssertEqual(box.width, 0.1, accuracy: 1e-9)
        XCTAssertEqual(box.height, 0.2 * 3888 / 5184, accuracy: 1e-9)
    }

    func testTheSameBirdFromTwoTilesIsKeptOnceAtItsBetterScore() {
        let birds = BirdDetector.withoutDuplicates([
            DetectedBird(score: 0.68, box: CGRect(x: 0.354, y: 0.516, width: 0.094, height: 0.069)),
            DetectedBird(score: 0.77, box: CGRect(x: 0.354, y: 0.514, width: 0.095, height: 0.071)),
            DetectedBird(score: 0.80, box: CGRect(x: 0.762, y: 0.501, width: 0.033, height: 0.021)),
        ])
        XCTAssertEqual(birds.map(\.score), [0.80, 0.77])
    }
}

final class BirdDetectorModelTests: XCTestCase {
    private let sample = "1097140_SanRafael_20261206_1412_OM-3_OM-100-400mm-F5.0-6.3-II.jpg"
    private let expected: [(name: String, centreX: Double, centreY: Double, width: Double, height: Double)] = [
        ("Great Egret", 0.393, 0.473, 0.086, 0.128),
        ("Snowy Egret", 0.349, 0.727, 0.187, 0.111),
        ("near coot", 0.763, 0.537, 0.038, 0.033),
        ("Great Blue Heron", 0.333, 0.581, 0.140, 0.113),
        ("far coot", 0.563, 0.292, 0.023, 0.019),
        ("flying bird", 0.517, 0.686, 0.025, 0.035),
    ]

    func testFindsEachBirdInTheAppPreviewAndNothingElse() async throws {
        let detector = BirdDetector(directory: try BirdClassifier.defaultDirectory())
        try XCTSkipUnless(detector.isInstalled, "bird detector not built")
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("samples").appendingPathComponent(sample)
        try XCTSkipUnless(FileManager.default.fileExists(atPath: url.path), "\(sample) not in samples/")

        let birds = try await detector.detect(try preview(url))
        for bird in birds {
            print(String(format: "bird %.3f  centre %.3f %.3f  size %.3f %.3f", bird.score,
                         bird.box.midX, bird.box.midY, bird.box.width, bird.box.height))
        }
        XCTAssertEqual(birds.count, expected.count)
        for want in expected {
            XCTAssertTrue(birds.contains { abs($0.box.midX - want.centreX) < 0.01 && abs($0.box.midY - want.centreY) < 0.01
                && abs($0.box.width - want.width) < 0.01 && abs($0.box.height - want.height) < 0.01 },
                          "\(want.name) not found")
        }
    }

    /// The app's 2048px oriented preview, which is what the detector will see there.
    private func preview(_ url: URL) throws -> CGImage {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                       kCGImageSourceThumbnailMaxPixelSize: 2048,
                       kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary
        return try XCTUnwrap(CGImageSourceCreateThumbnailAtIndex(source, 0, options))
    }
}
