import CoreGraphics
import ImageIO
import XCTest

@testable import SwiftSelectCore

final class BirdClassifierInputTests: XCTestCase {
    func testLandscapeCropTruncatesTheLongSideAndRoundsTheOffset() {
        // torchvision: 5184x3888 resizes to 298x224 (298.67 truncated), crop offset round(37.0) = 37.
        XCTAssertEqual(BirdClassifierInput.drawRect(width: 5184, height: 3888),
                       CGRect(x: -37, y: 0, width: 298, height: 224))
    }

    func testPortraitCropUsesTheSameRuleVertically() {
        XCTAssertEqual(BirdClassifierInput.drawRect(width: 3888, height: 5184),
                       CGRect(x: 0, y: -37, width: 224, height: 298))
    }

    func testHalfPixelOffsetRoundsLikePython() {
        // 301x224 leaves a 38.5 px margin; torchvision's round() takes halves to even, so 38, not 39.
        XCTAssertEqual(BirdClassifierInput.drawRect(width: 301, height: 224).minX, -38)
    }

    func testOddVerticalMarginCropsTheExtraRowFromTheBottom() {
        // 224x301: torchvision crops 38 rows off the top, so 39 come off the bottom, CGContext's origin.
        XCTAssertEqual(BirdClassifierInput.drawRect(width: 224, height: 301).minY, -39)
    }

    func testPixelsAreNormalisedPlanarRGB() throws {
        let image = try solidImage(red: 255, green: 0, blue: 128)
        let array = try BirdClassifierInput.pixels(from: image)
        XCTAssertEqual(array.shape, [1, 3, 224, 224])
        let plane = 224 * 224
        XCTAssertEqual(array[0].floatValue, (1 - 0.48145466) / 0.26862954, accuracy: 1e-4)
        XCTAssertEqual(array[plane].floatValue, (0 - 0.4578275) / 0.26130258, accuracy: 1e-4)
        XCTAssertEqual(array[2 * plane + 500].floatValue, (128.0 / 255 - 0.40821073) / 0.27577711, accuracy: 1e-4)
    }

    private func solidImage(red: UInt8, green: UInt8, blue: UInt8) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 400, height: 300, bitsPerComponent: 8, bytesPerRow: 1600,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(srgbRed: CGFloat(red) / 255, green: CGFloat(green) / 255,
                                     blue: CGFloat(blue) / 255, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 400, height: 300))
        return try XCTUnwrap(context.makeImage())
    }
}

final class SpeciesEmbeddingTableTests: XCTestCase {
    private let table = SpeciesEmbeddingTable(
        codes: ["leasan", "wessan", "dunlin"],
        values: [1, 0, 0.8, 0.6, 0, 1])

    func testScoresOnlyTheRequestedSpeciesBestFirst() {
        let scores = table.scores(imageEmbedding: [1, 0], speciesCodes: ["dunlin", "leasan"])
        XCTAssertEqual(scores.map(\.speciesCode), ["leasan", "dunlin"])
        XCTAssertEqual(scores.map(\.probability).reduce(0, +), 1, accuracy: 1e-5)
    }

    func testSoftmaxUsesClipLogitScale() {
        // Cosines 1.0 and 0.8, so the gap in logits is 100 x 0.2 = 20.
        let scores = table.scores(imageEmbedding: [1, 0], speciesCodes: ["leasan", "wessan"])
        XCTAssertEqual(scores[0].probability, 1 / (1 + exp(-20)), accuracy: 1e-6)
    }

    func testUnknownAndDuplicateCodesAreIgnored() {
        let scores = table.scores(imageEmbedding: [1, 0], speciesCodes: ["leasan", "leasan", "x00001"])
        XCTAssertEqual(scores, [BirdSpeciesScore(speciesCode: "leasan", probability: 1)])
    }

    func testWrongEmbeddingSizeGivesNoScores() {
        XCTAssertEqual(table.scores(imageEmbedding: [1, 0, 0], speciesCodes: ["leasan"]), [])
    }
}

final class CompiledModelCacheTests: XCTestCase {
    func testCompiledNameFollowsThePackageNameAndModificationTime() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let package = folder.appendingPathComponent("BioCLIP2Image.mlpackage")
        try Data().write(to: package)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_765_000_000)], ofItemAtPath: package.path)
        XCTAssertEqual(CompiledModelCache.compiledFileName(for: package), "BioCLIP2Image-1765000000.mlmodelc")
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_766_000_000)], ofItemAtPath: package.path)
        XCTAssertEqual(CompiledModelCache.compiledFileName(for: package), "BioCLIP2Image-1766000000.mlmodelc")
    }
}

final class BirdIdentificationServiceTests: XCTestCase {
    func testConfidentPickNeedsMostOfTheProbability() {
        let least = BirdSpeciesScore(speciesCode: "leasan", probability: 0.76)
        XCTAssertEqual(BirdIdentificationService.confidentPick([least]), least)
        XCTAssertNil(BirdIdentificationService.confidentPick(
            [BirdSpeciesScore(speciesCode: "leasan", probability: 0.45)]))
        XCTAssertNil(BirdIdentificationService.confidentPick(
            [BirdSpeciesScore(speciesCode: "comgol", probability: 0.52)]))
        XCTAssertNil(BirdIdentificationService.confidentPick([]))
    }

    func testPickMustAlsoLeadTheWidestCrop() {
        let close = [BirdSpeciesScore(speciesCode: "comgol", probability: 0.9), BirdSpeciesScore(speciesCode: "buffle", probability: 0.1)]
        let wide = [BirdSpeciesScore(speciesCode: "buffle", probability: 0.9), BirdSpeciesScore(speciesCode: "comgol", probability: 0.1)]
        let goldeneyeLed = [close, close, wide]
        XCTAssertEqual(BirdIdentificationService.averaged(goldeneyeLed).first?.speciesCode, "comgol")
        XCTAssertNil(BirdIdentificationService.agreedPick(
            BirdIdentificationService.averaged(goldeneyeLed), framings: goldeneyeLed))
        let bufflehead = [close, wide, wide]
        XCTAssertEqual(BirdIdentificationService.agreedPick(
            BirdIdentificationService.averaged(bufflehead), framings: bufflehead)?.speciesCode, "buffle")
    }

    func testCropIsTheBoxInPixelsPaddedEachSideWithinTheFrame() throws {
        let image = try XCTUnwrap(CGContext(
            data: nil, width: 1000, height: 500, bitsPerComponent: 8, bytesPerRow: 4000,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?
            .makeImage())
        // 0.4...0.6 across, 0.2...0.6 down = 200x200 px at (400, 100); padded 50 px each side.
        XCTAssertEqual(BirdIdentificationService.cropRect(for: CGRect(x: 0.4, y: 0.2, width: 0.2, height: 0.4), in: image, padding: 0.25),
                       CGRect(x: 350, y: 50, width: 300, height: 300))
        // At the corner the padding stops at the frame's edge.
        XCTAssertEqual(BirdIdentificationService.cropRect(for: CGRect(x: 0, y: 0, width: 0.1, height: 0.2), in: image, padding: 0.25),
                       CGRect(x: 0, y: 0, width: 125, height: 125))
    }

    func testAveragingTheFramingsLetsOnlyAnAgreedSpeciesStayConfident() {
        let framings = [
            [BirdSpeciesScore(speciesCode: "surfbi", probability: 0.6), BirdSpeciesScore(speciesCode: "leasan", probability: 0.4)],
            [BirdSpeciesScore(speciesCode: "leasan", probability: 0.8), BirdSpeciesScore(speciesCode: "surfbi", probability: 0.2)],
        ]
        let scores = BirdIdentificationService.averaged(framings)
        XCTAssertEqual(scores.map(\.speciesCode), ["leasan", "surfbi"])
        XCTAssertEqual(scores[0].probability, 0.6, accuracy: 0.0001)
        XCTAssertEqual(BirdIdentificationService.averaged([]), [])
    }

    func testNoSpeciesListSkipsWithoutTouchingTheModel() async {
        let classifier = BirdClassifier(directory: URL(fileURLWithPath: "/nonexistent"))
        let image = try! XCTUnwrap(CGContext(
            data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 32,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?
            .makeImage())
        let pick = await BirdIdentificationService.identify(image, speciesCodes: ["leasan"], classifier: classifier)
        XCTAssertNil(pick)
    }
}

/// End to end against the files `scripts/build-bioclip-model.py` installs and two real frames in the
/// gitignored `samples/`; skips when either is missing. Expected answers were confirmed by Brian and
/// match PyTorch (Least 0.76 on L1099620, against Marin's 228 recent species).
final class BirdClassifierModelTests: XCTestCase {
    /// Marin December rocky-shore confusions the LLMs actually produced, plus the coot's runner-up.
    private let candidates = ["leasan", "wessan", "dunlin", "surfbi", "blktur", "rudtur", "y00475", "sursco"]

    func testIdentifiesAmericanCoot() async throws {
        let scores = try await classify("L1099557.JPG")
        XCTAssertEqual(scores.first?.speciesCode, "y00475")
        XCTAssertGreaterThan(scores.first?.probability ?? 0, 0.95)
    }

    func testIdentifiesLeastSandpiperOnRocks() async throws {
        let scores = try await classify("L1099620.JPG")
        XCTAssertEqual(scores.first?.speciesCode, "leasan")
        XCTAssertGreaterThan(scores.first?.probability ?? 0, 0.6)
    }

    func testIdentifyGatesOnVisionThenPicksTheSpecies() async throws {
        let (classifier, image) = try loaded("L1099620.JPG")
        XCTAssertGreaterThanOrEqual(SceneTriageService.birdConfidence(in: image), BirdIdentificationService.birdGate)
        let pick = await BirdIdentificationService.identify(image, speciesCodes: candidates, classifier: classifier)
        XCTAssertEqual(pick?.speciesCode, "leasan")
    }

    /// Herons, egrets and coots, each named on its own crop. The flying bird was a Least
    /// Sandpiper; too small and blurred to name, it must not come back as anything else.
    func testIdentifiesEachBirdInAMixedGroup() async throws {
        let (classifier, image) = try loaded("1097140_SanRafael_20261206_1412_OM-3_OM-100-400mm-F5.0-6.3-II.jpg", fullResolution: true)
        let detector = try installedDetector()
        let picks = await BirdIdentificationService.identifyEach(
            image, speciesCodes: candidates + waterbirds, classifier: classifier, detector: detector)
        XCTAssertEqual(image.width, 3326, "the full frame, not upscaled")
        XCTAssertEqual(Set(picks.map(\.speciesCode)), ["greegr", "snoegr", "y00475", "grbher3"])
    }

    /// The same scene from the RAW: a 3:4 portrait frame, where squeezing the whole frame to the
    /// detector's 640x640 dropped the heron to 0.64. Tiles bring it back. Read from the DxO folder,
    /// not samples/, so it skips on another machine.
    func testFindsTheHeronInTheFullRawFrame() async throws {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
            "Pictures/DxO/12 December/06/1097140_SanRafael_20261206_1412_OM-3_OM-100-400mm-F5.0-6.3-II.orf")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: url.path), "San Rafael RAW not on this machine")
        let classifier = BirdClassifier(directory: try BirdClassifier.defaultDirectory())
        try XCTSkipUnless(classifier.isInstalled, "bird classifier not built")
        let image = try NativeMetadataReader().extractPreview(
            at: url, maxPixelSize: BirdIdentificationService.fullResolutionMaxPixelSize)
        let picks = await BirdIdentificationService.identifyEach(
            image, speciesCodes: candidates + waterbirds, classifier: classifier, detector: try installedDetector())
        XCTAssertEqual(Set(picks.map(\.speciesCode)), ["greegr", "snoegr", "y00475", "grbher3"])
    }

    /// Three Least Sandpipers, one preening in a pose BioCLIP reads as Surfbird at some framings.
    func testAwkwardPoseIsNotNamedAsALookAlike() async throws {
        let (classifier, image) = try loaded("L1099620.JPG", fullResolution: true)
        let picks = await BirdIdentificationService.identifyEach(
            image, speciesCodes: candidates, classifier: classifier, detector: try installedDetector())
        XCTAssertEqual(picks.map(\.speciesCode), ["leasan"])
    }

    /// Three backlit female Buffleheads (L1099795, 2026-12-13). One faces the camera with its cheek
    /// patch hidden; its close crops read Common Goldeneye (average 0.52 on the Mac, 0.67 on the
    /// iPad) while its widest crop says Bufflehead, which is what keeps the Goldeneye out.
    func testBackLitFemaleBuffleheadIsNotNamedAsAGoldeneye() async throws {
        let (classifier, image) = try loaded("L1099795.ORF", fullResolution: true)
        let picks = await BirdIdentificationService.identifyEach(
            image, speciesCodes: divingDucks, classifier: classifier, detector: try installedDetector())
        XCTAssertEqual(picks.map(\.speciesCode), ["buffle"])
    }

    func testSingleCootIsNamed() async throws {
        let (classifier, image) = try loaded("L1099557.JPG", fullResolution: true)
        let picks = await BirdIdentificationService.identifyEach(
            image, speciesCodes: candidates, classifier: classifier, detector: try installedDetector())
        XCTAssertEqual(picks.map(\.speciesCode), ["y00475"])
    }

    /// Female diving ducks a Bufflehead is confused with, from the Marin December list.
    private let divingDucks = ["buffle", "comgol", "bargol", "gresca", "lessca", "rinduc", "commer", "hoomer",
                               "rebmer", "rudduc", "lotduc", "whwsco2", "sursco", "y00475", "mallar3"]

    private func installedDetector() throws -> BirdDetector {
        let detector = BirdDetector(directory: try BirdClassifier.defaultDirectory())
        try XCTSkipUnless(detector.isInstalled, "bird detector not built")
        return detector
    }

    /// Herons, egrets and ducks of a Marin December shoreline, for the mixed-group frame.
    private let waterbirds = ["greegr", "snoegr", "grbher3", "bcnher", "mallar3", "gadwal", "amewig",
                              "buffle", "doccor", "brnpel", "baleag", "turvul", "rebmer", "bkbplo"]

    private func classify(_ name: String) async throws -> [BirdSpeciesScore] {
        let (classifier, image) = try loaded(name)
        return try await classifier.classify(image, speciesCodes: candidates)
    }

    private func loaded(_ name: String, fullResolution: Bool = false) throws -> (BirdClassifier, CGImage) {
        let classifier = BirdClassifier(directory: try BirdClassifier.defaultDirectory())
        try XCTSkipUnless(classifier.isInstalled, "bird classifier not built")
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("samples").appendingPathComponent(name)
        try XCTSkipUnless(FileManager.default.fileExists(atPath: url.path), "\(name) not in samples/")
        guard fullResolution else { return (classifier, try preview(url)) }
        return (classifier, try NativeMetadataReader().extractPreview(
            at: url, maxPixelSize: BirdIdentificationService.fullResolutionMaxPixelSize))
    }

    /// The app's 2048px oriented preview, which is what the classifier will see there.
    private func preview(_ url: URL) throws -> CGImage {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                       kCGImageSourceThumbnailMaxPixelSize: 2048,
                       kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary
        return try XCTUnwrap(CGImageSourceCreateThumbnailAtIndex(source, 0, options))
    }
}
