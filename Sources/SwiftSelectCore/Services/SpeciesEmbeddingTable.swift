import Foundation

/// One BioCLIP text embedding per eBird species, built offline by `scripts/build-bioclip-model.py`
/// (`species-codes.json` names the rows of `species-embeddings.f32`, float32 rows x dim, already
/// L2-normalised). Keyed by eBird species code so a region's sightings list selects rows directly.
public struct SpeciesEmbeddingTable: Sendable {
    public let dimension: Int
    private let rowByCode: [String: Int]
    private let values: [Float]

    public init(codes: [String], values: [Float]) {
        dimension = codes.isEmpty ? 0 : values.count / codes.count
        rowByCode = Dictionary(codes.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        self.values = values
    }

    public init(directory: URL) throws {
        let codes = try JSONDecoder().decode(
            [String].self, from: Data(contentsOf: directory.appendingPathComponent("species-codes.json")))
        let data = try Data(contentsOf: directory.appendingPathComponent("species-embeddings.f32"))
        let values = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        self.init(codes: codes, values: values)
    }

    /// Softmax of 100 x cosine over the given species only, best first. 100 is CLIP's learned logit
    /// scale; restricting the softmax to the seasonal list is what keeps out-of-range species from
    /// soaking up probability. Codes with no row (hybrids, "sp." entries) are skipped.
    public func scores(imageEmbedding: [Float], speciesCodes: [String]) -> [BirdSpeciesScore] {
        let codes = Array(Set(speciesCodes)).filter { rowByCode[$0] != nil }
        guard !codes.isEmpty, imageEmbedding.count == dimension else { return [] }
        let logits = codes.map { 100 * cosine(imageEmbedding, row: rowByCode[$0]!) }
        let peak = logits.max()!
        let exps = logits.map { exp($0 - peak) }
        let total = exps.reduce(0, +)
        return zip(codes, exps)
            .map { BirdSpeciesScore(speciesCode: $0, probability: $1 / total) }
            .sorted { $0.probability > $1.probability }
    }

    private func cosine(_ embedding: [Float], row: Int) -> Float {
        let start = row * dimension
        var sum: Float = 0
        for index in 0..<dimension { sum += embedding[index] * values[start + index] }
        return sum
    }
}

public struct BirdSpeciesScore: Sendable, Equatable {
    public let speciesCode: String
    public let probability: Float
}
