import Foundation
import SwiftSelectCore

enum ExifToolError: Error, LocalizedError {
    case processFailed(status: Int32, stderr: String)
    case invalidOutput
    case timedOut
    /// The write finished without an error but the picture itself is not what it was. The backup
    /// has been restored over it, so the file is as it was before the write.
    case imageDataChanged

    /// Without this, `localizedDescription` on a plain `Error` renders as Foundation's
    /// "The operation couldn't be completed. (SwiftSelect.ExifToolError error 0.)" — which is
    /// what every caller that reports a save failure was showing, throwing away a `stderr` that
    /// already said exactly what was wrong.
    ///
    /// exiftool puts its `Error:`/`Warning:` lines on stderr and its "N image files updated" tally
    /// on stdout, so stderr is the diagnosis. Only the first line is used: a batch write reports one
    /// error per file, and they are near-always the same cause repeated.
    var errorDescription: String? {
        switch self {
        case .processFailed(let status, let stderr):
            let firstLine = stderr
                .split(separator: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .first { !$0.isEmpty }
            return firstLine ?? "exiftool exited with status \(status)"
        case .invalidOutput:
            return "exiftool returned output that could not be read"
        case .timedOut:
            return "exiftool timed out"
        case .imageDataChanged:
            return "the image data changed during the write, so the original was put back"
        }
    }
}

/// Thin wrapper around the `exiftool` binary. All EXIF/IPTC/XMP read/write goes through here —
/// no hand-rolled metadata parsing. See docs/ARCHITECTURE.md "exiftool integration".
struct ExifToolClient: MetadataWriter {
    /// `-j -G1 -a -s` matches the reference app's read command: JSON output, grouped tag names,
    /// duplicate tags allowed, short tag names. See docs/SPEC.md §2.
    /// `-u` adds the tags exiftool has no name for: a Lumix custom photo style's name is one
    /// (`Panasonic_0x00d5`). It makes the output about a third larger on an S9 JPEG.
    private static let readArguments = ["-j", "-G1", "-a", "-s", "-u"]

    /// Only for the write-back's last batch, over the files an ordinary write refused - see
    /// `leniency` and `exifIsUnwritable`. Every other caller keeps exiftool's refusals.
    var lenient = false

    /// Reads full metadata for one file as exiftool's raw JSON object (one entry per requested tag
    /// group). Field-mapping to `PhotoAsset` happens one layer up.
    func readMetadata(at url: URL) async throws -> [String: Any] {
        let output = try await run(arguments: Self.readArguments + [url.path])
        guard let array = try JSONSerialization.jsonObject(with: output) as? [[String: Any]],
              let first = array.first
        else {
            throw ExifToolError.invalidOutput
        }
        return first
    }

    /// Requests below this size are read in one exiftool invocation; larger batches are split so
    /// one invocation's runtime/output stays bounded for large import sessions.
    private static let readChunkSize = 50

    /// Reads full metadata for many files, batching them into as few exiftool invocations as
    /// possible. exiftool's cost per invocation is dominated by process/Perl-interpreter startup
    /// rather than the actual file read, so reading N files one at a time is roughly N times
    /// slower than reading them together.
    ///
    /// Each URL maps to either its metadata dictionary or the error that occurred reading it, so
    /// one unreadable or slow file in a chunk falls back to an individual `readMetadata(at:)`
    /// retry instead of failing every other file batched alongside it.
    func readMetadata(at urls: [URL]) async throws -> [URL: Result<[String: Any], Error>] {
        var results: [URL: Result<[String: Any], Error>] = [:]
        for chunk in stride(from: 0, to: urls.count, by: Self.readChunkSize).map({
            Array(urls[$0..<min($0 + Self.readChunkSize, urls.count)])
        }) {
            let bySourceFile = (try? await runChunk(chunk)) ?? [:]
            for url in chunk {
                if let match = bySourceFile[url.path] {
                    results[url] = .success(match)
                    continue
                }
                do {
                    results[url] = .success(try await readMetadata(at: url))
                } catch {
                    results[url] = .failure(error)
                }
            }
        }
        return results
    }

    /// Best-effort batched read for one chunk, keyed by exiftool's `SourceFile` tag. Any URL
    /// missing from the returned dictionary is retried individually by the caller, so this never
    /// throws.
    private func runChunk(_ urls: [URL]) async throws -> [String: [String: Any]] {
        let output = try await run(arguments: Self.readArguments + urls.map(\.path))
        guard let array = try? JSONSerialization.jsonObject(with: output) as? [[String: Any]] else {
            return [:]
        }
        var bySourceFile: [String: [String: Any]] = [:]
        for entry in array {
            if let sourceFile = entry["SourceFile"] as? String {
                bySourceFile[sourceFile] = entry
            }
        }
        return bySourceFile
    }

    /// Only the tags capture-set grouping needs, and `-n` so they come back as the camera's raw
    /// numbers rather than exiftool's prose — `DriveMode`'s shot index and `StackedImage`'s source
    /// frame count only exist in the raw form.
    ///
    /// `-u` is what makes the interval-shooting counter readable at all: exiftool has no name for
    /// Olympus CameraSettings `0x0605` and suppresses unnamed tags without it.
    ///
    /// `Caption-Abstract` rides along because ImageIO reads it back empty on camera-original
    /// JPEGs, and this pass already visits every file at folder load. `SerialNumber` rides along
    /// for `ShotIdentity`: it sits in the Olympus maker note, which ImageIO does not expose.
    ///
    /// `SequenceNumber` is the Panasonic counterpart of `DriveMode`'s shot index, read for the
    /// Lumix S9. `WBShiftAB` and `WBShiftGM` are the only thing separating the three frames of its
    /// white balance bracket, and `FilterEffect` the only thing separating a filtered JPEG from the
    /// plain one the camera can save beside it.
    ///
    /// `OffsetTimeOriginal` is the camera's UTC offset, which ImageIO leaves off a Lumix RW2; without it
    /// a RAW-only shot is matched to Timeline as if the camera were on this Mac's zone.
    private static let groupingArguments = [
        "-j", "-s", "-n", "-u",
        "-DriveMode", "-Olympus_CameraSettings_0x0605", "-StackedImage",
        "-ArtFilterEffect", "-PictureMode", "-ExposureCompensation", "-Caption-Abstract",
        "-SerialNumber", "-SequenceNumber", "-WBShiftAB", "-WBShiftGM", "-FilterEffect",
        "-OffsetTimeOriginal",
    ]

    /// Five tags is a fraction of a full read's output, so this runs in much larger chunks than
    /// `readMetadata(at:)` — a folder of several hundred frames costs only a handful of launches.
    private static let groupingChunkSize = 250

    /// What one folder-load pass learns about each file: the maker-note signals
    /// `CaptureGroupingService` groups by, and any non-empty caption.
    struct FolderScan {
        var signals: [URL: CaptureSignals] = [:]
        var captions: [URL: String] = [:]
        var serials: [URL: String] = [:]
        var utcOffsets: [URL: Int] = [:]
    }

    /// Reads a whole folder's `FolderScan` at once.
    ///
    /// Best-effort throughout: a file exiftool couldn't read is simply absent from the result, and
    /// grouping falls back to the timestamp gap for it. There is no per-file retry the way
    /// `readMetadata(at:)` has one — a missing signal degrades grouping, it doesn't fail a save.
    func readFolderScan(at urls: [URL]) async throws -> FolderScan {
        var scan = FolderScan()
        for chunk in stride(from: 0, to: urls.count, by: Self.groupingChunkSize).map({
            Array(urls[$0..<min($0 + Self.groupingChunkSize, urls.count)])
        }) {
            guard let output = try? await run(arguments: Self.groupingArguments + chunk.map(\.path)),
                let entries = try? JSONSerialization.jsonObject(with: output) as? [[String: Any]]
            else { continue }
            for entry in entries {
                guard let sourceFile = entry["SourceFile"] as? String else { continue }
                let url = URL(fileURLWithPath: sourceFile)
                scan.signals[url] = Self.groupingSignals(from: entry)
                let caption = Self.text(entry["Caption-Abstract"])
                if !caption.isEmpty { scan.captions[url] = caption }
                // `-n` returns the maker note's fixed-width field, serial then padding spaces.
                let serial = Self.text(entry["SerialNumber"]).trimmingCharacters(in: .whitespaces)
                if !serial.isEmpty { scan.serials[url] = serial }
                if let offset = NativeMetadataReader.utcOffsetSeconds(fromExifOffset: Self.text(entry["OffsetTimeOriginal"])) {
                    scan.utcOffsets[url] = offset
                }
            }
        }
        return scan
    }

    static func groupingSignals(from entry: [String: Any]) -> CaptureSignals {
        var render = [
            CaptureSignals.artFilterEffect(numbers(entry["ArtFilterEffect"])),
            text(entry["PictureMode"]), text(entry["ExposureCompensation"]),
        ]
        // A Lumix white balance bracket writes three frames from one exposure: same instant, no
        // sequence number, and only the white balance shift differing (checked on an S9 card:
        // A-B shift 0, -4, +4). In the render it makes them a rendering bracket, not three presses.
        if entry["SequenceNumber"] != nil {
            render.append(
                CaptureSignals.whiteBalanceShift(
                    numbers(entry["WBShiftAB"]).first, numbers(entry["WBShiftGM"]).first))
            // "Simultaneous record without filter" does the same with a filter: two JPEGs from one
            // exposure, one filtered (`0 1` for Expressive) and one plain (`0 0`).
            render.append(text(entry["FilterEffect"]))
        }
        var signals = CaptureSignals.grouping(
            driveMode: numbers(entry["DriveMode"]),
            intervalCounter: numbers(entry["Olympus_CameraSettings_0x0605"]),
            stackedImage: numbers(entry["StackedImage"]),
            render: render)
        // Panasonic writes no `DriveMode`. Its `SequenceNumber` is 0 on a single shot and counts
        // from 1 inside a burst or bracket, restarting each time (checked on a Lumix S9 card: a
        // 3-frame exposure bracket and an 11-frame focus bracket), so it means the same thing.
        if signals.shotNumber == nil, let sequence = numbers(entry["SequenceNumber"]).first,
            sequence > 0
        {
            signals.shotNumber = sequence
        }
        return signals
    }

    private static func numbers(_ value: Any?) -> [Int] {
        if let number = value as? NSNumber { return [number.intValue] }
        guard let string = value as? String else { return [] }
        return string.split(separator: " ").compactMap { Int($0) }
    }

    private static func text(_ value: Any?) -> String {
        switch value {
        case let string as String: return string
        case let number as NSNumber: return number.stringValue
        default: return ""
        }
    }

    /// Writes title/description/keywords/GPS to a single file. `title` is per-file-unique (it's
    /// usually rename-derived), so it's only exposed here, never in the batched overload below —
    /// see docs/SPEC.md §3.
    ///
    /// Relies on exiftool's own automatic `<path>_original` backup rather than `-overwrite_original`:
    /// on success the backup is deleted; on failure the backup is restored over the (possibly
    /// half-written) file so the write is all-or-nothing from the caller's perspective.
    func write(
        title: String?, description: String, keywords: [String], gps: GPSCoordinate?,
        subjectDistance: Double? = nil, instructions: String? = nil, identity: ShotTags? = nil,
        to url: URL
    ) async throws {
        try await write(title: title, description: description, keywords: keywords, gps: gps,
                        subjectDistance: subjectDistance, instructions: instructions,
                        identity: identity, timeoutSeconds: Self.singleFileTimeout, to: url)
    }

    /// The same write with the allowance named rather than fixed. An overload rather than a
    /// defaulted parameter because the plain signature above is the `MetadataWriter` witness, and
    /// Swift matches a protocol requirement on the exact signature.
    ///
    /// The fixed 12 s is right for a local file, where the cost is exiftool starting up. It is not
    /// right over SMB: exiftool rewrites a file by copying it, so a full read and a full write
    /// cross the link, and 26,033 of the photo index's 57,071 captioned files need longer than 12 s
    /// on that arithmetic alone. See `WriteBackPlan.timeoutSeconds(bytes:)`.
    func write(
        title: String?, description: String, keywords: [String], gps: GPSCoordinate?,
        subjectDistance: Double? = nil, instructions: String? = nil, identity: ShotTags? = nil,
        timeoutSeconds: Double, verifyImageData: Bool = false, to url: URL
    ) async throws {
        try MetadataWriteFieldRules.validate(gps: gps)
        let assignments = Self.leniency(lenient) + Self.writeArguments(
            title: title, description: description, keywords: keywords, gps: gps,
            subjectDistance: subjectDistance, instructions: instructions, identity: identity)
        do {
            do {
                _ = try await runWrite(assignments: assignments, paths: [url.path],
                                       timeoutSeconds: timeoutSeconds)
            } catch let error as ExifToolError where lenient && Self.exifIsUnwritable(error) {
                // exiftool wrote nothing, so there is no backup to restore before trying again.
                _ = try await runWrite(assignments: Self.withoutEXIFDescription(assignments),
                                       paths: [url.path], timeoutSeconds: timeoutSeconds)
            }
            if verifyImageData {
                try await checkImageData(of: url, timeoutSeconds: timeoutSeconds)
            }
            cleanupBackup(for: url)
        } catch {
            removeTempFileLeftByTimeout(error, for: url)
            restoreBackupIfPresent(for: url)
            throw error
        }
    }

    /// `-m` lets exiftool write past its `[minor]` errors. Measured on the NAS write-back's refusals
    /// (2026-09-29): 970 DxO DNGs and Nik TIFs carry an OM maker-note preview exiftool cannot read,
    /// and with `-m` each wrote with its image data hash unchanged and no tag lost.
    static func leniency(_ lenient: Bool) -> [String] {
        lenient ? ["-m"] : []
    }

    /// A broken InteropIFD - 549 Samsung SGH-I917 phone JPEGs, "Truncated InteropIFD directory" or
    /// "Bad format (0) for InteropIFD entry 0" - stops exiftool rewriting the EXIF block at all, and
    /// `-m` does not help. IFD0:ImageDescription is the only EXIF field the write-back sets, and
    /// those files have none, so without it the IPTC and XMP halves write and ImageIO still reads
    /// the caption back.
    static func exifIsUnwritable(_ error: ExifToolError) -> Bool {
        guard case .processFailed(_, let stderr) = error else { return false }
        return stderr.contains("InteropIFD")
    }

    static func withoutEXIFDescription(_ assignments: [String]) -> [String] {
        assignments.filter { !$0.hasPrefix("-IFD0:ImageDescription=") }
    }

    /// Compares the picture - exiftool's ImageDataHash, metadata excluded - of the written file
    /// against the `_original` backup, before that backup is deleted. exiftool's exit status only
    /// says it believes the write worked; this is the proof that the pixels came through.
    ///
    /// Both files were just read and written, so both are in the page cache and this costs little
    /// even over SMB.
    ///
    /// Both are hashed through symlinks with no extension, because exiftool lets the extension
    /// decide whether it hashes at all: an OM-3 `.ORF` gets no ImageDataHash, while the same bytes
    /// under any other name - its own `.ORF_original` backup included - do. Compared as named, every
    /// ORF would look damaged (proven 2026-09-25: file and backup renamed alike hash identically).
    /// Through the links, both sides are identified by content, and ORF is verified too.
    private func checkImageData(of url: URL, timeoutSeconds: Double) async throws {
        let links = FileManager.default.temporaryDirectory
            .appendingPathComponent("imagedata-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: links, withIntermediateDirectories: true)
        // Only symlinks live here, so removing the directory never touches a photograph.
        defer { try? FileManager.default.removeItem(at: links) }
        let before = links.appendingPathComponent("before")
        let after = links.appendingPathComponent("after")
        try FileManager.default.createSymbolicLink(at: before, withDestinationURL: backupURL(for: url))
        try FileManager.default.createSymbolicLink(at: after, withDestinationURL: url)

        let output = try await run(
            arguments: ["-j", "-ImageDataHash", "-api", "ImageHashType=SHA256",
                        before.path, after.path],
            timeoutSeconds: timeoutSeconds)
        guard let records = try? JSONSerialization.jsonObject(with: output) as? [[String: Any]]
        else { throw ExifToolError.invalidOutput }
        func hash(_ link: URL) -> String? {
            records.first { $0["SourceFile"] as? String == link.path }?["ImageDataHash"] as? String
        }
        guard Self.imageDataSurvived(before: hash(before), after: hash(after)) else {
            throw ExifToolError.imageDataChanged
        }
    }

    /// The rule, apart from the I/O so it can be tested. exiftool 13.55 has no image-data hash for
    /// PSD or GIF (checked 2026-09-25 on real files), so neither side having one means there is
    /// nothing to compare, and the write stands as it did before this check existed. A hash that
    /// was there before and is gone after is a file exiftool can no longer parse - a failure.
    static func imageDataSurvived(before: String?, after: String?) -> Bool {
        switch (before, after) {
        case (nil, nil): return true
        case let (before?, after?): return before == after
        default: return false
        }
    }

    /// Writes the same description/keywords/GPS to every file in `urls` in one exiftool invocation
    /// — the batching optimization from docs/ARCHITECTURE.md "exiftool integration". Grouping files
    /// by identical target values is the caller's job (e.g. a capture-set save); this method just
    /// writes whatever list it's given.
    ///
    /// exiftool's exit code reflects the whole invocation, not which of several files in it
    /// succeeded (confirmed empirically: a batch with one bad path among good ones still writes the
    /// good ones but exits non-zero). So on any failure this restores every file's backup — even
    /// ones exiftool did manage to write — rather than guessing which succeeded, then retries each
    /// file individually so a single bad file doesn't cost the whole group its write.
    func write(description: String, keywords: [String], gps: GPSCoordinate?, to urls: [URL]) async throws -> [URL: Result<Void, Error>] {
        try MetadataWriteFieldRules.validate(gps: gps)
        guard !urls.isEmpty else { return [:] }

        let assignments = Self.writeArguments(
            title: nil, description: description, keywords: keywords, gps: gps, subjectDistance: nil,
            instructions: nil, identity: nil)
        return await writeBatch(assignments: assignments, to: urls) { url in
            try await write(title: nil, description: description, keywords: keywords, gps: gps, to: url)
        }
    }

    /// Writes only the GPS tags to every file in `urls`, leaving description, keywords and
    /// everything else as they are - for locating a selection of different subjects at once, where
    /// the full write would copy the selected photo's description onto all of them.
    func writeLocation(_ gps: GPSCoordinate, to urls: [URL]) async throws -> [URL: Result<Void, Error>] {
        try MetadataWriteFieldRules.validate(gps: gps)
        guard !urls.isEmpty else { return [:] }
        let assignments = Self.gpsArguments(gps)
        return await writeBatch(assignments: assignments, to: urls) { url in
            do {
                _ = try await runWrite(assignments: assignments, paths: [url.path],
                                       timeoutSeconds: Self.singleFileTimeout)
                cleanupBackup(for: url)
            } catch {
                removeTempFileLeftByTimeout(error, for: url)
                restoreBackupIfPresent(for: url)
                throw error
            }
        }
    }

    /// One exiftool call for all of `urls`; on any failure, restores every backup and retries each
    /// file alone through `writeOne`, so one bad file doesn't cost the rest their write.
    private func writeBatch(
        assignments: [String], to urls: [URL], writeOne: (URL) async throws -> Void
    ) async -> [URL: Result<Void, Error>] {
        do {
            _ = try await runWrite(assignments: assignments, paths: urls.map(\.path),
                                   timeoutSeconds: Self.batchTimeoutPerFile * Double(urls.count))
            for url in urls { cleanupBackup(for: url) }
            return Dictionary(uniqueKeysWithValues: urls.map { ($0, .success(())) })
        } catch {
            for url in urls {
                removeTempFileLeftByTimeout(error, for: url)
                restoreBackupIfPresent(for: url)
            }
            var results: [URL: Result<Void, Error>] = [:]
            for url in urls {
                do {
                    try await writeOne(url)
                    results[url] = .success(())
                } catch {
                    results[url] = .failure(error)
                }
            }
            return results
        }
    }

    /// The GPS tags alone - shared by the full write and `writeLocation`, which writes nothing else.
    static func gpsArguments(_ gps: GPSCoordinate) -> [String] {
        var arguments = [
            "-GPSLatitude=\(gps.latitude)",
            "-GPSLatitudeRef=\(gps.latitude >= 0 ? "N" : "S")",
            "-GPSLongitude=\(gps.longitude)",
            "-GPSLongitudeRef=\(gps.longitude >= 0 ? "E" : "W")",
        ]
        if let altitude = gps.altitude {
            arguments.append("-GPSAltitude=\(altitude)")
            // exiftool's default (non-numeric) write mode only recognizes GPSAltitudeRef's
            // descriptive PrintConv strings as input — writing the raw byte value ("0"/"1")
            // directly is silently coerced to 0 regardless of what's given (confirmed
            // empirically against exiftool 13.55; the Python reference app writes the raw
            // byte and appears to have the same latent bug).
            arguments.append("-GPSAltitudeRef=\(altitude >= 0 ? "Above Sea Level" : "Below Sea Level")")
        }
        return arguments
    }

    /// Matches the reference app's per-file/per-file-in-batch timeouts (12s per file) — see
    /// docs/ARCHITECTURE.md "exiftool integration".
    private static let singleFileTimeout: Double = 12
    private static let batchTimeoutPerFile: Double = 12

    /// Builds the `-TAG=value` argv per docs/SPEC.md §3's field->tag table. Keywords are cleared
    /// (blank `-IPTC:Keywords=`/`-XMP-dc:Subject=`) before being rewritten one `-tag=value` pair at
    /// a time — the idempotent way to "replace the keyword list" with exiftool, since its `+=`
    /// append operator would duplicate keywords on every re-save.
    static func writeArguments(
        title: String?, description: String, keywords: [String], gps: GPSCoordinate?,
        subjectDistance: Double?, instructions: String?, identity: ShotTags?
    ) -> [String] {
        // Declare the legacy IIM block UTF-8, first, so everything below it is stored as written.
        // Without this exiftool encodes IIM as cp1252 and anything outside it becomes a literal "?":
        // "ЛЕБЕДКА" came back as "???????" and "Māori" as "M?ori", while the XMP half - which is
        // UTF-8 by definition - held both correctly. IIM carries no charset unless told, so a reader
        // is guessing either way; saying UTF8 is the only answer that is true.
        //
        // The cost is real but not ours to pay. Changing the declared charset makes exiftool
        // re-encode IIM fields this write never touches: a pre-existing City of "Zürich" went from
        // c3bc to fc while the block now claims UTF8, which is mojibake. That is a hazard for files
        // already holding non-ASCII in City, By-line, CopyrightNotice and the like - and the index
        // says there are none. Across all 58,568 photographs queued for write-back, exactly two
        // carry any of those fields at all and both are pure ASCII, which re-encodes to itself.
        // One file already declares UTF8. So this is safe for the library it will be run against,
        // and a file arriving later with a non-ASCII City is the case to re-measure before trusting.
        var arguments: [String] = ["-IPTC:CodedCharacterSet=UTF8"]
        if let title {
            arguments.append("-IPTC:ObjectName=\(title)")
            arguments.append("-XMP-dc:Title=\(title)")
        }
        arguments.append("-IPTC:Caption-Abstract=\(description)")
        arguments.append("-XMP-dc:Description=\(description)")
        // The third copy, and it is the one that decides whether anything else can read the other
        // two. ImageIO merges IFD0:ImageDescription, IPTC:Caption-Abstract and XMP-dc:Description
        // into a single description, and the blank field wins: the OM-3 writes an empty
        // IFD0:ImageDescription into every JPEG, so CGImageSourceCopyPropertiesAtIndex returned ""
        // for both the IPTC caption and the TIFF description on files whose IPTC and XMP exiftool
        // showed carrying the caption. Proven 2026-09-25 on real OM-3 JPEGs: filling this field, or
        // deleting it, made ImageIO read the caption back in both places.
        //
        // That matters because the iPad reads only through ImageIO - PhotoAssetLoader into
        // NativeMetadataReader - so without this line a description written on the Mac is invisible
        // there. The Mac hid the gap behind its own exiftool correction pass.
        //
        // Filled rather than deleted, so the three copies stay in step, which is what Lightroom
        // does. It also means Photos, Finder and Spotlight show the description.
        arguments.append("-IFD0:ImageDescription=\(description)")
        // IPTC's accessibility alt text (standard 2021.1) gets the same string: it's the one field
        // in this app whose job is already "describe what's in the picture", which is exactly what
        // alt text is for. Lightroom Classic 12.3+ shows it in its own metadata box, and it's what
        // a WordPress plugin reads to fill the alt attribute. Its sibling ExtDescrAccessibility is
        // deliberately left unwritten — it's for a *longer* description of a complex image, and
        // there's no second source here to fill it with; copying the same text into both would just
        // show duplicate data in tools that display them separately.
        arguments.append("-XMP-iptcCore:AltTextAccessibility=\(description)")

        arguments.append("-IPTC:Keywords=")
        arguments.append("-XMP-dc:Subject=")
        for keyword in MetadataWriteFieldRules.normalizedKeywords(keywords) {
            arguments.append("-IPTC:Keywords=\(keyword)")
            arguments.append("-XMP-dc:Subject=\(keyword)")
        }

        if let gps { arguments += gpsArguments(gps) }

        // Standard EXIF/XMP home for focus distance (metres), so viewers that don't parse Olympus
        // MakerNotes still show it — the maker-note tag this app reads for display is where OM bodies
        // record it, but they leave EXIF:SubjectDistance itself empty.
        if let subjectDistance {
            arguments.append("-EXIF:SubjectDistance=\(subjectDistance)")
            arguments.append("-XMP-exif:SubjectDistance=\(subjectDistance)")
        }

        // The in-camera creative-dial look (see `CameraLookParsing`), which no standard tag carries.
        // Instructions is the destination because a probe of six candidate fields found it's one of
        // only four DxO PhotoLab surfaces at all, and the only one of those not already spoken for.
        // Legacy IPTC IIM caps SpecialInstructions at 256 characters where XMP has no limit, so the
        // IIM half is truncated rather than letting exiftool reject the whole write; the XMP half
        // always carries the full string.
        if let instructions, !instructions.isEmpty {
            arguments.append("-IPTC:SpecialInstructions=\(String(instructions.prefix(256)))")
            arguments.append("-XMP-photoshop:Instructions=\(instructions)")
        }

        // The `ShotIdentity` ids. XMP only: DxO PhotoLab mirrors the set id into the legacy IIM
        // field by itself on export, so writing that half here would add nothing a reader needs.
        if let identity {
            arguments.append("-XMP-xmpMM:DocumentID=\(identity.documentID)")
            arguments.append("-XMP-xmpMM:OriginalDocumentID=\(identity.originalDocumentID)")
            arguments.append("-XMP-photoshop:TransmissionReference=\(identity.setID)")
        }

        // Recompute the IPTC digest, because this write always changes the legacy IIM block.
        // Photoshop stores IPTCDigest as a checksum of that block so Adobe apps can tell whether a
        // non-XMP-aware tool edited IIM behind XMP's back; leaving it stale makes Bridge and
        // Photoshop offer a metadata-conflict prompt. Both halves get identical text here, so the
        // conflict is a nuisance rather than a real disagreement - but a prompt on a file nobody
        // edited is still wrong, and for a file carrying no digest yet this writes a correct one.
        //
        // This is correct on JPEG and PSD but not on TIFF, where it takes a second invocation of
        // its own - see `reconcileTIFFDigests`.
        arguments.append("-IPTCDigest=new")
        return arguments
    }

    /// Reads a sidecar `NativeMetadataWriter` wrote and folds its fields into the original file
    /// via the normal dual IPTC/XMP write path, then deletes the sidecar — turning a provisional
    /// edit made where a direct write wasn't safe (see `NativeMetadataWriter`'s doc comment) into
    /// the same authoritative in-file metadata a direct save produces here. No-op (returns
    /// `false`) if no sidecar exists for `url`.
    ///
    /// Reads `GPSLatitude#`/`GPSLongitude#` (the `#` suffix) rather than the default formatted
    /// strings — this needs the signed decimal value `write(...)` expects, not exiftool's
    /// human-readable "45 deg 31' 22.80\" N".
    func foldInSidecarIfPresent(for url: URL) async throws -> Bool {
        let sidecar = NativeMetadataWriter.sidecarURL(for: url)
        guard FileManager.default.fileExists(atPath: sidecar.path) else { return false }

        let output = try await run(
            arguments: [
                "-j", "-Title", "-Description", "-Subject", "-GPSLatitude#", "-GPSLongitude#",
                sidecar.path,
            ])
        guard let array = try JSONSerialization.jsonObject(with: output) as? [[String: Any]],
            let fields = array.first
        else {
            throw ExifToolError.invalidOutput
        }

        var gps: GPSCoordinate?
        if let latitude = fields["GPSLatitude"] as? Double,
            let longitude = fields["GPSLongitude"] as? Double
        {
            gps = GPSCoordinate(latitude: latitude, longitude: longitude, altitude: nil)
        }

        try await write(
            title: fields["Title"] as? String,
            description: fields["Description"] as? String ?? "",
            keywords: fields["Subject"] as? [String] ?? [],
            gps: gps,
            to: url)

        try FileManager.default.removeItem(at: sidecar)
        return true
    }

    private func backupURL(for url: URL) -> URL {
        url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent + "_original")
    }

    private func cleanupBackup(for url: URL) {
        try? FileManager.default.removeItem(at: backupURL(for: url))
    }

    static func tempFileURL(for url: URL) -> URL {
        url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent + "_exiftool_tmp")
    }

    /// exiftool writes the new file beside the old one as `<name>_exiftool_tmp` and renames it at
    /// the end. Terminated on a timeout it never gets to delete that file, and while it exists every
    /// later write to the photograph fails with "Temporary file already exists" (proven 2026-09-25:
    /// SIGTERM mid-write on a local 270 MB DNG left it behind). Only after a timeout is it known to
    /// be ours: exiftool refuses to start when one already exists, so after any other failure a
    /// leftover belongs to some other write and is not touched. It is a partial copy, never the
    /// photograph, which is why it is deleted outright rather than trashed.
    func removeTempFileLeftByTimeout(_ error: Error, for url: URL) {
        guard case ExifToolError.timedOut = error else { return }
        try? FileManager.default.removeItem(at: Self.tempFileURL(for: url))
    }

    private func restoreBackupIfPresent(for url: URL) {
        let backup = backupURL(for: url)
        guard FileManager.default.fileExists(atPath: backup.path) else { return }
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.moveItem(at: backup, to: url)
    }

    /// Homebrew install locations to fall back to when `PATH` doesn't resolve exiftool. macOS
    /// launches .app bundles (Dock/Finder) with a minimal PATH (`/usr/bin:/bin:/usr/sbin:/sbin`)
    /// that excludes these, so a `PATH`-only lookup that works when run from Xcode/a terminal
    /// fails silently once bundled.
    private static let homebrewExiftoolCandidates = [
        "/opt/homebrew/bin/exiftool",  // Apple Silicon
        "/usr/local/bin/exiftool",  // Intel
    ]

    /// Resolved once per process: checks `PATH` first (covers `swift run`/Xcode where the
    /// launching shell's environment is inherited), then the known Homebrew locations.
    /// Internal rather than private so a test can invoke the same binary this client does,
    /// instead of hardcoding a path that differs between Apple Silicon and Intel.
    static let exiftoolPath: String = {
        if let pathVariable = ProcessInfo.processInfo.environment["PATH"] {
            for directory in pathVariable.split(separator: ":") {
                let candidate = "\(directory)/exiftool"
                if FileManager.default.isExecutableFile(atPath: candidate) {
                    return candidate
                }
            }
        }
        for candidate in homebrewExiftoolCandidates {
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return "exiftool"
    }()

    /// Coordinates `run(arguments:timeoutSeconds:)`'s three independent async completion sources
    /// (stdout drained to EOF, stderr drained to EOF, process termination) and resumes the
    /// continuation exactly once all three have reported in — see that method's doc comment for
    /// why stdout/stderr must be drained on their own background reads rather than only inside
    /// `terminationHandler`.
    private final class RunCompletionState: @unchecked Sendable {
        private let lock = NSLock()
        private var stdoutData: Data?
        private var stderrData: Data?
        private var termination: (status: Int32, didTimeOut: Bool)?
        private var resumed = false
        private let continuation: CheckedContinuation<Data, Error>

        init(continuation: CheckedContinuation<Data, Error>) {
            self.continuation = continuation
        }

        func receiveStdout(_ data: Data) {
            lock.lock()
            stdoutData = data
            lock.unlock()
            tryResume()
        }

        func receiveStderr(_ data: Data) {
            lock.lock()
            stderrData = data
            lock.unlock()
            tryResume()
        }

        func receiveTermination(status: Int32, didTimeOut: Bool) {
            lock.lock()
            termination = (status, didTimeOut)
            lock.unlock()
            tryResume()
        }

        /// The launch itself failed, so the three normal completion sources will never all report
        /// in. Routed through the same `resumed` flag rather than resuming the continuation
        /// directly at the call site: the two background reads are already dispatched by the time
        /// `process.run()` can throw, and once their pipes hit EOF they would resume this same
        /// continuation a second time — which traps.
        func receiveLaunchFailure(_ error: Error) {
            lock.lock()
            guard !resumed else {
                lock.unlock()
                return
            }
            resumed = true
            lock.unlock()
            continuation.resume(throwing: error)
        }

        private func tryResume() {
            lock.lock()
            guard !resumed, let stdoutData, let stderrData, let termination else {
                lock.unlock()
                return
            }
            resumed = true
            lock.unlock()

            if termination.didTimeOut {
                continuation.resume(throwing: ExifToolError.timedOut)
                return
            }
            guard termination.status == 0 else {
                let stderr = String(data: stderrData, encoding: .utf8) ?? ""
                continuation.resume(
                    throwing: ExifToolError.processFailed(status: termination.status, stderr: stderr))
                return
            }
            continuation.resume(returning: stdoutData)
        }
    }

    /// `Process.terminationHandler` and the timeout's `DispatchWorkItem` both run on background
    /// queues concurrently with each other, so the flag they race on needs its own lock rather than
    /// a plain captured `var` (which the Swift 6 concurrency checker correctly flags as unsafe).
    private final class TimeoutState: @unchecked Sendable {
        private let lock = NSLock()
        private var didTimeOut = false
        var workItem: DispatchWorkItem?

        /// Called from the timeout's `DispatchWorkItem` — `Process.terminate()` on an
        /// already-exited process is a harmless no-op, so no race check is needed here.
        func markTimedOut() {
            lock.lock()
            defer { lock.unlock() }
            didTimeOut = true
        }

        /// Called from `terminationHandler`. Cancels the timeout (it's moot once the process has
        /// exited on its own) and reports whether the timeout had already fired.
        ///
        /// Dropping the reference matters as much as cancelling it. This object is captured by the
        /// work item's block, so holding the item here is a retain cycle that `cancel()` does not
        /// break: neither side is ever freed, and the block's other capture — the `Process`, and
        /// through it both `Pipe`s — leaks its file descriptors for the life of the app. Measured
        /// at two descriptors per timed run, which is every file the app writes.
        func cancelAndCheckTimedOut() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            workItem?.cancel()
            workItem = nil
            return didTimeOut
        }
    }

    /// Runs `exiftool` and returns its stdout, or throws on a nonzero exit/timeout.
    ///
    /// stdout/stderr are drained on their own background reads started right after `process.run()`,
    /// not from inside `terminationHandler` — `readDataToEndOfFile()` blocks on each `read()` until
    /// data is available or EOF, so this drains continuously as exiftool writes rather than waiting
    /// for the process to exit first. That distinction matters: a `-j -G1 -a -s` read across even a
    /// couple of files can push stdout past the pipe's ~64KB kernel buffer (Olympus/OM System
    /// MakerNotes are especially verbose), and if that's left undrained until termination, exiftool
    /// blocks on its own `write()` into the full pipe and can never reach exit — deadlocking this
    /// call forever. `RunCompletionState` resumes the continuation once stdout, stderr, and
    /// termination have all reported in, however they interleave.
    /// Runs a write with the `-TAG=value` assignments handed over in a UTF-8 argfile rather than
    /// as arguments, and only the paths on argv.
    ///
    /// Foundation's `Process` encodes each argument with the file-system representation, which on
    /// Darwin is canonically *decomposed*. A precomposed "è" (U+00E8) therefore reaches exiftool as
    /// "e" followed by U+0300. Proven with `/bin/echo`: Swift holds `00E8`, the child sees
    /// `65 cc 80`, where the same text through a shell arrives as `c3 a8`. exiftool faithfully
    /// writes what it was given, so the XMP half ends up decomposed - visually identical, a
    /// different string - and the IPTC IIM half, which has no combining marks, stores a literal "?"
    /// in place of the accent. Measured on a real write: "Soufrière" came back from IIM as
    /// "Soufrie?re". Declaring the block UTF-8 does not help here: the argument is already mangled
    /// by the time exiftool sees it, whatever charset it is then stored in.
    ///
    /// An argfile is read as bytes, one argument a line, so nothing re-encodes the values. Paths
    /// stay on argv deliberately: there the decomposed form is what APFS wants.
    ///
    /// Two cases keep the plain argv path. Assignments that are entirely ASCII cannot be changed by
    /// the encoding, so they take the route they always took. A value containing a newline cannot
    /// go in a line-delimited argfile at all, and losing an accent is a smaller harm than an
    /// argument silently splitting in two - the photo index's 57,130 captions and 696,430 keywords
    /// contain no newline, but a description typed in the app could.
    private func runWrite(assignments: [String], paths: [String],
                          timeoutSeconds: Double) async throws -> Data {
        // -P keeps the file's modification time. A photograph with no EXIF date is dated by it -
        // here in ProcessMoveService, and in the photo index - so without it a caption write
        // re-dated 457 index photographs to the day they were captioned.
        let output = try await runAssignments(assignments: ["-P"] + assignments, paths: paths,
                                              timeoutSeconds: timeoutSeconds)
        await reconcileTIFFDigests(paths: paths, timeoutSeconds: timeoutSeconds)
        return output
    }

    /// Re-sets the IPTC digest on TIFF targets, which need a pass of their own.
    ///
    /// Measured on exiftool 13.55: an invocation that both changes the legacy IIM block and sets
    /// `-IPTCDigest=new` gets the digest right on JPEG and on PSD, and wrong on TIFF - the stored
    /// value matches neither the block before the write nor the block after it, so the file keeps
    /// warning "IPTCDigest is not current. XMP may be out of sync" and Adobe apps keep offering a
    /// metadata-conflict prompt. It is not our argv: plain exiftool does the same in either
    /// argument order, with or without clearing the old digest in the same call, and on a TIFF that
    /// carries no digest at all as well as one that does. A second, digest-only invocation
    /// reconciles it every time, which is what this is.
    ///
    /// Deliberately best-effort. The caption is already written and correct by this point, and a
    /// digest is advisory metadata about the *other* half of a write both halves of which agree -
    /// so a failure here leaves the file exactly as it would have been without this pass, and must
    /// not unwind a good write. `-overwrite_original` because the caller has already cleaned up its
    /// `_original`, and a second backup would outlive the run.
    ///
    /// The cost is a second full rewrite, which over SMB means the bytes cross the link twice more:
    /// 85 files and 21.7 GB of the 58,196-file write-back set, about 38 minutes of Wi-Fi.
    private func reconcileTIFFDigests(paths: [String], timeoutSeconds: Double) async {
        let tiffs = paths.filter {
            let ext = ($0 as NSString).pathExtension.lowercased()
            return ext == "tif" || ext == "tiff"
        }
        guard !tiffs.isEmpty else { return }
        _ = try? await run(arguments: ["-P", "-overwrite_original", "-IPTCDigest=new"] + tiffs,
                           timeoutSeconds: timeoutSeconds)
    }

    private func runAssignments(assignments: [String], paths: [String],
                                timeoutSeconds: Double) async throws -> Data {
        let needsArgFile = assignments.contains { !$0.allSatisfy(\.isASCII) }
        let hasNewline = assignments.contains { $0.contains(where: \.isNewline) }
        guard needsArgFile, !hasNewline else {
            return try await run(arguments: assignments + paths, timeoutSeconds: timeoutSeconds)
        }

        let argFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("swiftselect-write-\(UUID().uuidString).args")
        try Data((assignments.joined(separator: "\n") + "\n").utf8).write(to: argFile)
        defer { try? FileManager.default.removeItem(at: argFile) }
        return try await run(arguments: ["-@", argFile.path] + paths, timeoutSeconds: timeoutSeconds)
    }

    private func run(arguments: [String], timeoutSeconds: Double? = nil) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: Self.exiftoolPath)
            process.arguments = arguments

            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe

            let timeoutState = TimeoutState()
            let completion = RunCompletionState(continuation: continuation)

            DispatchQueue.global(qos: .utility).async {
                completion.receiveStdout(stdoutPipe.fileHandleForReading.readDataToEndOfFile())
            }
            DispatchQueue.global(qos: .utility).async {
                completion.receiveStderr(stderrPipe.fileHandleForReading.readDataToEndOfFile())
            }

            process.terminationHandler = { finished in
                let didTimeOut = timeoutState.cancelAndCheckTimedOut()
                completion.receiveTermination(status: finished.terminationStatus, didTimeOut: didTimeOut)
            }

            do {
                try process.run()
                if let timeoutSeconds {
                    // `[weak process]` so a finished run's descriptors come back immediately rather
                    // than at the deadline: `asyncAfter` holds the work item until then even once
                    // it is cancelled, and a strong capture would pin the process — and both pipes
                    // — for the full timeout. A run that beat the clock leaves nothing to
                    // terminate, so the optional is simply nil by then.
                    let workItem = DispatchWorkItem { [weak process] in
                        timeoutState.markTimedOut()
                        process?.terminate()
                    }
                    timeoutState.workItem = workItem
                    DispatchQueue.global().asyncAfter(deadline: .now() + timeoutSeconds, execute: workItem)
                }
            } catch {
                // The child never started, so nothing will ever close the write ends and the two
                // reads above would block forever on their pipes, holding both descriptors and a
                // dispatch thread each. Closing them here gives those reads their EOF.
                try? stdoutPipe.fileHandleForWriting.close()
                try? stderrPipe.fileHandleForWriting.close()
                completion.receiveLaunchFailure(error)
            }
        }
    }
}
