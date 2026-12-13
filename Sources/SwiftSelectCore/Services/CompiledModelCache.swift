import CoreML
import Foundation
import os

/// Loads a Core ML package the build scripts wrote, compiling it once into a cache folder.
/// Compiling BioCLIP's 580 MB package takes about 14 s on the Mac, so the compiled copy is kept and
/// reused until the package is rebuilt. Keeping it out of the package's folder leaves that folder
/// as only the scripts' output, safe to copy to another device as is.
public enum CompiledModelCache {
    private static let logger = Logger(subsystem: "SwiftSelect", category: "CompiledModelCache")

    /// A SwiftSelect folder in Caches: the unsandboxed Mac app shares ~/Library/Caches with others.
    /// Derived data the system may purge; it's then rebuilt.
    public static let defaultDirectory = FileManager.default
        .urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("SwiftSelect", isDirectory: true)

    static func load(package: URL, compiledDirectory: URL) async throws -> MLModel {
        let compiled = compiledDirectory.appendingPathComponent(compiledFileName(for: package))
        if !FileManager.default.fileExists(atPath: compiled.path) {
            let start = Date()
            let temporary = try await MLModel.compileModel(at: package)
            try FileManager.default.createDirectory(at: compiledDirectory, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: temporary, to: compiled)
            logger.log("Compiled \(package.lastPathComponent, privacy: .public) in \(Date().timeIntervalSince(start), format: .fixed(precision: 1), privacy: .public)s")
        }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .all
        return try await MLModel.load(contentsOf: compiled, configuration: configuration)
    }

    /// Named after the package and its modification time, so a rebuilt or newly copied model
    /// compiles to a new name and is never served a stale copy. Nothing is deleted: an old copy
    /// just sits in Caches until the system clears it.
    static func compiledFileName(for package: URL) -> String {
        // FileManager, not URL.resourceValues: a URL caches its values and would miss a rebuild.
        let modified = (try? FileManager.default.attributesOfItem(atPath: package.path))?[.modificationDate]
            as? Date ?? .distantPast
        return "\(package.deletingPathExtension().lastPathComponent)-\(Int(modified.timeIntervalSince1970)).mlmodelc"
    }
}
