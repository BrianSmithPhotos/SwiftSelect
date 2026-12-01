import Foundation

public enum HandoffError: Error, Equatable {
    case notRaw(URL)
    case sourceNotFound(URL)
}

/// Hands one RAW to myGreycard: a verified copy under the name Process & Move would give it, and
/// the `.xmp` sidecar Process & Move would write, both in a folder the two apps share. The source
/// and the library are untouched, so a later Process & Move of the set runs as if this never
/// happened. RAW only: myGreycard renders the file itself, so the art-filter note and the camera
/// look would misdescribe its export, and the focus distance is left out as greycard ignores it.
public struct HandoffService {
    private let metadataWriter = NativeMetadataWriter()
    private let renameService: RenameService

    public init(renameService: RenameService = RenameService()) {
        self.renameService = renameService
    }

    /// Copies `asset` into `folder` and writes its sidecar beside it; returns the copy. A copy left
    /// from an earlier handoff of the same frame is replaced, as myGreycard empties the folder only
    /// once it has opened a file.
    public func handOff(
        asset: PhotoAsset, renameContext: RenameContext, to folder: URL, identity: ShotTags? = nil
    ) async throws -> URL {
        guard PhotoAssetLoader.isRaw(asset.url) else { throw HandoffError.notRaw(asset.url) }
        guard FileManager.default.fileExists(atPath: asset.url.path) else {
            throw HandoffError.sourceNotFound(asset.url)
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = renameService.buildFilename(for: renameContext)
        let destination = folder.appendingPathComponent(name)
        try copyVerified(asset.url, to: destination)
        try await metadataWriter.write(
            title: (name as NSString).deletingPathExtension,
            description: asset.descriptionText,
            keywords: AutoMetadataRules.keywordsWithAutoTokens(
                asset.keywords, artFilterToken: nil, cameraToken: asset.cameraModel,
                lensToken: asset.lensModel, soocToken: ""),
            gps: ProcessMoveService.gpsCoordinate(for: asset),
            identity: identity,
            to: destination)
        return destination
    }

    /// Copied to a staging name and swapped in with `replaceItemAt`, so an earlier copy is replaced
    /// in one step rather than deleted first, and a failed copy never takes the real name.
    private func copyVerified(_ source: URL, to destination: URL) throws {
        let staging = destination.deletingLastPathComponent()
            .appendingPathComponent(".handoff-\(UUID().uuidString).\(source.pathExtension)")
        try FileManager.default.copyItem(at: source, to: staging)
        do {
            try CopyVerification.verify(source: source, destination: staging)
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: staging)
        } catch {
            _ = try? FileManager.default.trashItem(at: staging, resultingItemURL: nil)
            throw error
        }
    }
}
