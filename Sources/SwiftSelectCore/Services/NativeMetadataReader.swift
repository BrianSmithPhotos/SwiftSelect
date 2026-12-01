import CoreGraphics
import CoreImage
import Foundation
import ImageIO

public enum NativeMetadataError: Error {
    case unreadableFile
}

/// Reads EXIF/IPTC/GPS metadata directly via ImageIO — no `exiftool` subprocess, no
/// process-launch cost, and none of the PATH-resolution issues documented in
/// docs/ARCHITECTURE.md's "Resolving the exiftool binary" section. ImageIO also hands back
/// already-decimal GPS/aperture/exposure values instead of exiftool's raw DMS/fraction strings,
/// so there's no coordinate-parsing logic to port from the reference app's `_parse_dms_coordinate`.
///
/// Scope note: this does not reach manufacturer maker-note fields (Olympus's
/// ArtFilterEffect/PictureMode/StackedImage/FocusDistance tags used for the reference app's
/// art-filter detection and this app's Focus Distance display — see docs/SPEC.md §2). ImageIO only
/// exposes maker-note dictionaries it has a built-in decoder for, and Olympus's proprietary tags
/// aren't among them; `exiftool` remains the
/// only reliable source for those, so this reader is a prototype for the *standard* EXIF/IPTC/GPS
/// field set, not a full `ExifToolClient` replacement yet.
///
/// Second gap, and it now has an answer. On a real OM SYSTEM camera JPEG, ImageIO read back an
/// empty `Caption-Abstract`/description even though the on-disk IPTC bytes were correct (checked by
/// parsing the raw IPTC IIM dataset directly — the `2:120` entry is present with the right value;
/// `exiftool`'s own read agrees). Both `CGImageSourceCopyPropertiesAtIndex`'s IPTC dictionary and
/// `CGImageMetadataCreateFromXMPData`'s `dc:description` came back empty; byline/copyright/keywords
/// in the same file read correctly.
///
/// The rule, proven 2026-09-25: ImageIO merges `IFD0:ImageDescription`, `IPTC:Caption-Abstract` and
/// `XMP-dc:Description` into one description, and the blank field wins. The camera writes a
/// present-but-blank (32 zero bytes) EXIF `ImageDescription` into every JPEG, so that blank vetoed
/// the caption the other two carried. Two copies of one file differing only in that field read back
/// `""` and the caption. `ExifToolClient` now writes all three, which closes it — and matters most
/// on the iPad, which reads only through this reader. It is not reproducible with a bare synthetic
/// fixture, because `exiftool` deletes the tag rather than leaving it present and empty.
///
/// For files written before that fix, the Mac's folder-load `exiftool` pass
/// (`ExifToolClient.readFolderScan(at:)`) supplies the caption instead, and
/// `SourceBrowserViewModel.loadArtFilterTokenIfNeeded()` still corrects it per selected asset for
/// anything that pass didn't cover.
///
/// macOS 27 (Golden Gate, 2026) note: Core Image RAW 9 overhauled `CIRAWFilter`'s demosaic/denoise
/// quality, but `extractPreview` below doesn't go through `CIRAWFilter`, so RAW 9 has no effect on
/// this reader's output. It would only become relevant if this app added a full-quality RAW render
/// path. (Note `extractPreview` passes `kCGImageSourceCreateThumbnailFromImageAlways`, so it does
/// *not* return the camera's embedded preview JPEG — ImageIO renders from the full image. On a RAW
/// file that means the framing is ImageIO's, not the camera's, and need not match the sibling JPEG.)
/// Also confirmed: ImageIO/`CGImageDestination` gained no new EXIF/IPTC/XMP write coverage in
/// macOS 27, so `exiftool` remains the only reliable write path — no change to the scope gap above.
public struct NativeMetadataReader: Sendable {
    public init() {}

    /// Reads the raw ImageIO property dictionary (EXIF/IPTC/GPS/TIFF sub-dictionaries) for one
    /// file. Works on JPEG and on RAW formats macOS has a built-in decoder for, including ORF.
    public func readMetadata(at url: URL) throws -> [String: Any] {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any]
        else {
            throw NativeMetadataError.unreadableFile
        }
        return properties
    }

    /// Maps the raw ImageIO dictionary onto the fields `PhotoAsset` exposes today.
    public func mapToPhotoAsset(url: URL, metadata: [String: Any]) -> PhotoAsset {
        var asset = PhotoAsset(id: url)

        let exif = metadata[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:]
        let tiff = metadata[kCGImagePropertyTIFFDictionary as String] as? [String: Any] ?? [:]
        let gps = metadata[kCGImagePropertyGPSDictionary as String] as? [String: Any] ?? [:]
        let iptc = metadata[kCGImagePropertyIPTCDictionary as String] as? [String: Any] ?? [:]

        let objectName = (iptc[kCGImagePropertyIPTCObjectName as String] as? String) ?? ""
        // Per docs/SPEC.md §4: no EXIF title yet, so the filename stem is the starting point
        // rather than a blank field — still user-editable, just not empty on first load.
        asset.title = objectName.isEmpty ? url.deletingPathExtension().lastPathComponent : objectName
        asset.descriptionText =
            (iptc[kCGImagePropertyIPTCCaptionAbstract as String] as? String)
            ?? (tiff[kCGImagePropertyTIFFImageDescription as String] as? String) ?? ""
        asset.keywords = (iptc[kCGImagePropertyIPTCKeywords as String] as? [String]) ?? []

        asset.cameraModel = (tiff[kCGImagePropertyTIFFModel as String] as? String) ?? ""
        asset.lensModel = (exif[kCGImagePropertyExifLensModel as String] as? String) ?? ""

        if let fNumber = Self.doubleValue(exif[kCGImagePropertyExifFNumber as String]) {
            asset.aperture = "f/\(Self.trimmedNumber(fNumber))"
        }
        if let exposureTime = Self.doubleValue(exif[kCGImagePropertyExifExposureTime as String]) {
            asset.shutterSpeed = Self.shutterSpeedText(exposureTime)
        }
        if let focalLength = Self.doubleValue(exif[kCGImagePropertyExifFocalLength as String]) {
            asset.focalLength = "\(Self.trimmedNumber(focalLength)) mm"
        }
        if let isoValues = exif[kCGImagePropertyExifISOSpeedRatings as String] as? [Int],
            let iso = isoValues.first
        {
            asset.iso = String(iso)
        }
        if let dateText = exif[kCGImagePropertyExifDateTimeOriginal as String] as? String {
            asset.capturedAt = Self.parseExifDate(dateText)
        }
        if let offsetText = exif[kCGImagePropertyExifOffsetTimeOriginal as String] as? String {
            asset.captureUTCOffsetSeconds = Self.utcOffsetSeconds(fromExifOffset: offsetText)
        }

        if let latitude = Self.doubleValue(gps[kCGImagePropertyGPSLatitude as String]),
            let latitudeRef = gps[kCGImagePropertyGPSLatitudeRef as String] as? String
        {
            asset.gpsLatitude = latitudeRef.uppercased() == "S" ? -latitude : latitude
        }
        if let longitude = Self.doubleValue(gps[kCGImagePropertyGPSLongitude as String]),
            let longitudeRef = gps[kCGImagePropertyGPSLongitudeRef as String] as? String
        {
            asset.gpsLongitude = longitudeRef.uppercased() == "W" ? -longitude : longitude
        }
        if let altitude = Self.doubleValue(gps[kCGImagePropertyGPSAltitude as String]) {
            let belowSeaLevel = (gps[kCGImagePropertyGPSAltitudeRef as String] as? Int) == 1
            asset.gpsAltitude = belowSeaLevel ? -altitude : altitude
        }

        return asset
    }

    /// Extracts a preview image without decoding full RAW pixel data — the native equivalent of
    /// exiftool's `-b -PreviewImage`. `kCGImageSourceCreateThumbnailWithTransform` applies the
    /// EXIF orientation for us, so (unlike the exiftool path in `image_loader.py`/
    /// `ExifToolClient`) there's no separate manual orientation-correction step needed.
    public func extractPreview(at url: URL, maxPixelSize: Int = 2048) throws -> CGImage {
        #if os(iOS)
            // iOS ImageIO ignores `FromImageAlways` for a RAW and hands back the camera's embedded
            // JPEG, look and all (a sepia art filter, say), so the grid and the AI would see the look
            // rather than the plain image the Mac shows. Proven on an S9 RW2, 2026-11-30.
            if PhotoAssetLoader.isRaw(url) { return try developPreview(at: url, maxPixelSize: maxPixelSize) }
        #endif
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            throw NativeMetadataError.unreadableFile
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else {
            throw NativeMetadataError.unreadableFile
        }
        return thumbnail
    }

    /// Develops a RAW's own sensor data with `CIRAWFilter`, never its embedded JPEG, scaled so the
    /// long edge is at most `maxPixelSize`. Draft mode trades demosaic quality for speed, which a
    /// preview can afford. `CIRAWFilter` applies the EXIF orientation itself. Internal, not iOS-only,
    /// so the Mac test suite can run it.
    func developPreview(at url: URL, maxPixelSize: Int) throws -> CGImage {
        guard let filter = CIRAWFilter(imageURL: url) else { throw NativeMetadataError.unreadableFile }
        let longEdge = max(filter.nativeSize.width, filter.nativeSize.height)
        guard longEdge > 0 else { throw NativeMetadataError.unreadableFile }
        filter.scaleFactor = Float(min(1, CGFloat(maxPixelSize) / longEdge))
        filter.isDraftModeEnabled = true
        guard let image = filter.outputImage,
            let developed = Self.previewContext.createCGImage(image, from: image.extent.integral)
        else { throw NativeMetadataError.unreadableFile }
        return developed
    }

    /// One context for every preview: a `CIContext` is costly to make and safe to share across threads.
    private static let previewContext = CIContext()

    /// Same as `extractPreview(at:maxPixelSize:)` but decodes on a background thread — for
    /// SwiftUI callers, where decoding a RAW preview on the caller's actor would block the UI.
    ///
    /// The decode runs on `previewDecodeQueue`'s ordinary threads, never on Swift's cooperative
    /// pool (so not `Task.detached`): RawCamera on macOS 27.2 deadlocks for good once roughly 20+
    /// RAW decodes are blocking cooperative threads at once, which a grid plus filmstrip of RW2
    /// tiles reaches easily. The same decodes on plain threads finish, even 64 wide (proven with a
    /// standalone repro, 2026-10-31).
    public func extractPreviewAsync(at url: URL, maxPixelSize: Int = 2048) async throws -> CGImage {
        try await withCheckedThrowingContinuation { continuation in
            Self.previewDecodeQueue.addOperation {
                continuation.resume(with: Result { try self.extractPreview(at: url, maxPixelSize: maxPixelSize) })
            }
        }
    }

    /// One decode per core: enough to keep the grid fed, and a cap on how many full-size RAW
    /// decodes can hold memory at the same moment.
    private static let previewDecodeQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "photos.briansmith.swiftselect.preview-decode"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = ProcessInfo.processInfo.activeProcessorCount
        return queue
    }()

    private static func doubleValue(_ value: Any?) -> Double? {
        (value as? NSNumber)?.doubleValue
    }

    /// Rounds to 2 decimal places before formatting — ImageIO hands back some RAW rational values
    /// (e.g. Olympus f-numbers) with Float32-to-Double conversion noise, such as 6.300000190736682
    /// instead of 6.3, so a plain `String(value)` would surface that noise directly in the UI.
    private static func trimmedNumber(_ value: Double) -> String {
        let rounded = (value * 100).rounded() / 100
        return rounded.truncatingRemainder(dividingBy: 1) == 0
            ? String(Int(rounded)) : String(rounded)
    }

    private static func shutterSpeedText(_ exposureTime: Double) -> String {
        guard exposureTime > 0 else { return "" }
        if exposureTime >= 1 {
            return "\(trimmedNumber(exposureTime))s"
        }
        return "1/\(Int((1 / exposureTime).rounded()))"
    }

    private static func parseExifDate(_ text: String) -> Date? {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        formatter.timeZone = TimeZone.current
        return formatter.date(from: text)
    }

    /// EXIF `OffsetTimeOriginal` ("+01:00", "-07:00") as seconds east of UTC. Public for the Mac's
    /// exiftool folder scan, which reads the same tag from RAWs that ImageIO leaves it off (RW2).
    public static func utcOffsetSeconds(fromExifOffset text: String) -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard trimmed.count == 6, let sign = trimmed.first, sign == "+" || sign == "-" else { return nil }
        let parts = trimmed.dropFirst().split(separator: ":")
        guard parts.count == 2, let hours = Int(parts[0]), let minutes = Int(parts[1]) else { return nil }
        let seconds = hours * 3600 + minutes * 60
        return sign == "-" ? -seconds : seconds
    }
}
