import CoreGraphics
import CoreML
import Foundation

/// Local bird species classifier: BioCLIP 2's image encoder (Core ML) scored against precomputed
/// species text embeddings. Files come from `scripts/build-bioclip-model.py`; nothing is
/// downloaded. Answers "which of these species", never "is this a bird" - BioCLIP calls a
/// windsurfer a bird at 0.89, so the caller gates on Vision's bird label first.
public actor BirdClassifier {
    public static let modelFileName = "BioCLIP2Image.mlpackage"

    private let directory: URL
    private let compiledDirectory: URL
    private var model: MLModel?
    private var table: SpeciesEmbeddingTable?

    /// `compiledDirectory` holds the device's own compiled copy; see `CompiledModelCache`.
    public init(directory: URL, compiledDirectory: URL = CompiledModelCache.defaultDirectory) {
        self.directory = directory
        self.compiledDirectory = compiledDirectory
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

    private func loadedModel() async throws -> MLModel {
        if let model { return model }
        let loaded = try await CompiledModelCache.load(
            package: directory.appendingPathComponent(Self.modelFileName), compiledDirectory: compiledDirectory)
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
