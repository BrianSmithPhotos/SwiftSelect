import XCTest

@testable import SwiftSelectCore

final class HandoffServiceTests: XCTestCase {
    private func makeTempDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    /// Fake bytes under a RAW name: the service copies and names the file, it never decodes it.
    private func makeRaw(in directory: URL, bytes: String = "raw bytes") throws -> PhotoAsset {
        let url = directory.appendingPathComponent("P1010042.ORF")
        try Data(bytes.utf8).write(to: url)
        var asset = PhotoAsset(id: url)
        asset.descriptionText = "My description"
        asset.keywords = ["mountain"]
        asset.cameraModel = "OM-1"
        asset.lensModel = "12-40mm F2.8"
        asset.capturedAt = DateComponents(
            calendar: Calendar(identifier: .gregorian), timeZone: .current,
            year: 2026, month: 7, day: 2, hour: 14, minute: 5
        ).date
        asset.gpsLatitude = 45.5
        asset.gpsLongitude = -122.6
        return asset
    }

    private func context(for asset: PhotoAsset) -> RenameContext {
        RenameContext(
            sourceURL: asset.url, capturedAt: asset.capturedAt, cameraModel: asset.cameraModel,
            lensModel: asset.lensModel, batch: "Yosemite", artFilterToken: nil)
    }

    func testCopiesUnderTheProcessMoveNameWithItsSidecar() async throws {
        let source = try makeTempDirectory()
        let folder = try makeTempDirectory().appendingPathComponent("Handoff")
        let asset = try makeRaw(in: source)
        let identity = ShotTags(documentID: "DOC-1", originalDocumentID: "DOC-1", setID: "SET-1")

        let copy = try await HandoffService().handOff(
            asset: asset, renameContext: context(for: asset), to: folder, identity: identity)

        let stem = "1010042_Yosemite_20260702_1405_OM-1_12-40mm-F2.8"
        XCTAssertEqual(copy.lastPathComponent, stem + ".orf")
        XCTAssertEqual(try Data(contentsOf: copy), try Data(contentsOf: asset.url))
        XCTAssertTrue(FileManager.default.fileExists(atPath: asset.url.path), "source is untouched")
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(),
            [stem + ".orf", stem + ".xmp"])
        let xmp = try String(contentsOf: folder.appendingPathComponent(stem + ".xmp"), encoding: .utf8)
        for expected in [stem, "My description", "mountain", "OM-1", "12-40mm F2.8", "45.5", "DOC-1"] {
            XCTAssertTrue(xmp.contains(expected), "sidecar lacks \(expected)")
        }
        XCTAssertFalse(xmp.contains("sooc"))
    }

    func testASecondHandoffOfTheFrameReplacesTheFirst() async throws {
        let source = try makeTempDirectory()
        let folder = try makeTempDirectory()
        var asset = try makeRaw(in: source, bytes: "first")
        _ = try await HandoffService().handOff(asset: asset, renameContext: context(for: asset), to: folder)
        asset = try makeRaw(in: source, bytes: "second")
        let copy = try await HandoffService().handOff(
            asset: asset, renameContext: context(for: asset), to: folder)

        XCTAssertEqual(try String(contentsOf: copy, encoding: .utf8), "second")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, 2)
    }

    func testRefusesAJPEG() async throws {
        let source = try makeTempDirectory()
        let url = source.appendingPathComponent("P1010042.JPG")
        try Data("jpeg".utf8).write(to: url)
        let asset = PhotoAsset(id: url)
        do {
            _ = try await HandoffService().handOff(
                asset: asset, renameContext: context(for: asset), to: try makeTempDirectory())
            XCTFail("a JPEG must be refused")
        } catch {
            XCTAssertEqual(error as? HandoffError, .notRaw(url))
        }
    }
}
