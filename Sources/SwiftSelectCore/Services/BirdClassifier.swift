import CoreGraphics
import CoreML
import Foundation
import os

/// Local bird species classifier: BioCLIP 2's image encoder (Core ML) scored against precomputed
/// species text embeddings. Files come from `scripts/build-bioclip-model.py`; nothing is
/// downloaded. Answers "which of these species", never "is this a bird" - BioCLIP calls a
/// windsurfer a bird at 0.89, so the caller gates on Vision's bird label first.
public actor BirdClassifier {
    public static let modelFileName = "BioCLIP2Image.mlpackage"
    private static let compiledFileName = "BioCLIP2Image.mlmodelc"
    private static let logger = Logger(subsystem: "SwiftSelect", category: "BirdClassifier")

    private let directory: URL
    private var model: MLModel?
    private var table: SpeciesEmbeddingTable?

    public init(directory: URL) {
        self.directory = directory
    }

    /// Where the build script's README says to put the files.
    public static func defaultDirectory() throws -> URL {
        try AppSupportDirectory.url(forFileNamed: "BirdClassifier")
    }

    public nonisolated var isInstalled: Bool {
        FileManager.default.fileExists(atPath: directory.appendingPathComponent(Self.modelFileName).path)
    }

    public func classify(_ image: CGImage, speciesCodes: [String]) async throws -> [BirdSpeciesScore] {
        let input = try BirdClassifierInput.pixels(from: image)
        let output = try await loadedModel().prediction(
            from: MLDictionaryFeatureProvider(dictionary: ["pixels": input]))
        let embedding = Self.normalised(output.featureValue(for: "embedding")!.multiArrayValue!)
        return try loadedTable().scores(imageEmbedding: embedding, speciesCodes: speciesCodes)
    }

    private func loadedTable() throws -> SpeciesEmbeddingTable {
        if let table { return table }
        let loaded = try SpeciesEmbeddingTable(directory: directory)
        table = loaded
        return loaded
    }

    /// Compiling the 580 MB package takes about 14 s, so the compiled model is kept beside it and
    /// reused on later launches.
    private func loadedModel() async throws -> MLModel {
        if let model { return model }
        let compiled = directory.appendingPathComponent(Self.compiledFileName)
        if !FileManager.default.fileExists(atPath: compiled.path) {
            let start = Date()
            let temporary = try await MLModel.compileModel(at: directory.appendingPathComponent(Self.modelFileName))
            try FileManager.default.moveItem(at: temporary, to: compiled)
            Self.logger.log("Compiled bird classifier in \(Date().timeIntervalSince(start), format: .fixed(precision: 1), privacy: .public)s")
        }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .all
        let loaded = try await MLModel.load(contentsOf: compiled, configuration: configuration)
        model = loaded
        return loaded
    }

    /// The fp16 model's output is already normalised; renormalising in float32 removes its rounding.
    private static func normalised(_ array: MLMultiArray) -> [Float] {
        let values = (0..<array.count).map { array[$0].floatValue }
        let norm = values.reduce(0) { $0 + $1 * $1 }.squareRoot()
        return values.map { $0 / norm }
    }
}
