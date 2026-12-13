import CoreGraphics
import CoreML
import Foundation

/// One bird the detector found.
public struct DetectedBird: Sendable, Equatable {
    public let score: Float
    /// Fractions of the frame, origin top-left.
    public let box: CGRect

    public init(score: Float, box: CGRect) {
        self.score = score
        self.box = box
    }
}

/// Local bird detector: RT-DETR v2 (COCO) reduced to its bird class, from
/// `scripts/build-bird-detector-model.py`, which installs it beside the classifier's files. Finds
/// each bird in a frame so the classifier can be given one bird at a time instead of a flock.
public actor BirdDetector {
    public static let modelFileName = "RTDETRBird.mlpackage"
    /// On the San Rafael heron-and-egrets frame every real bird scored 0.75 or more and everything
    /// below, down from 0.50, was debris, a reflection or rocks.
    public static let minimumScore: Float = 0.7

    private let directory: URL
    private let compiledDirectory: URL
    private var model: MLModel?

    public init(directory: URL, compiledDirectory: URL = CompiledModelCache.defaultDirectory) {
        self.directory = directory
        self.compiledDirectory = compiledDirectory
    }

    public nonisolated var isInstalled: Bool {
        FileManager.default.fileExists(atPath: directory.appendingPathComponent(Self.modelFileName).path)
    }

    /// Best first.
    public func detect(_ image: CGImage, minimumScore: Float = BirdDetector.minimumScore) async throws -> [DetectedBird] {
        let input = try BirdDetectorInput.pixels(from: image)
        let output = try await loadedModel().prediction(
            from: MLDictionaryFeatureProvider(dictionary: ["pixels": input]))
        return Self.birds(
            scores: Self.floats(output.featureValue(for: "birdScores")!.multiArrayValue!),
            boxes: Self.floats(output.featureValue(for: "boxes")!.multiArrayValue!),
            minimumScore: minimumScore)
    }

    /// `detect` over square tiles, boxes as fractions of the whole frame, best first. The model sees
    /// 640x640, so squeezing a whole 3:4 RAW shrinks each bird: on the San Rafael ORF the heron
    /// scored 0.64 squeezed and 0.77 on a square tile. A bird in the overlap of two tiles is found
    /// twice; `withoutDuplicates` keeps the better of the pair.
    public func detectInTiles(_ image: CGImage, minimumScore: Float = BirdDetector.minimumScore) async throws -> [DetectedBird] {
        var found: [DetectedBird] = []
        for tile in Self.tileRects(width: image.width, height: image.height) {
            guard let tileImage = image.cropping(to: tile) else { continue }
            for bird in try await detect(tileImage, minimumScore: minimumScore) {
                found.append(DetectedBird(score: bird.score, box: Self.frameBox(bird.box, tile: tile, width: image.width, height: image.height)))
            }
        }
        return Self.withoutDuplicates(found)
    }

    /// Squares with the short side's length, spread evenly from one end of the long side to the
    /// other: one for a square frame, two overlapping ones for 3:4 or 2:3.
    static func tileRects(width: Int, height: Int) -> [CGRect] {
        let side = min(width, height)
        let long = max(width, height)
        let count = (long + side - 1) / side
        let step = count > 1 ? Double(long - side) / Double(count - 1) : 0
        return (0..<count).map { index in
            let offset = (Double(index) * step).rounded()
            return width >= height
                ? CGRect(x: offset, y: 0, width: Double(side), height: Double(side))
                : CGRect(x: 0, y: offset, width: Double(side), height: Double(side))
        }
    }

    /// A box in a tile's fractions, as fractions of the whole frame.
    static func frameBox(_ box: CGRect, tile: CGRect, width: Int, height: Int) -> CGRect {
        CGRect(
            x: (tile.minX + box.minX * tile.width) / Double(width),
            y: (tile.minY + box.minY * tile.height) / Double(height),
            width: box.width * tile.width / Double(width),
            height: box.height * tile.height / Double(height))
    }

    /// Best first, dropping any box that overlaps a better one by more than half (intersection over
    /// union): the same bird seen from two tiles.
    static func withoutDuplicates(_ birds: [DetectedBird]) -> [DetectedBird] {
        var kept: [DetectedBird] = []
        for bird in birds.sorted(by: { $0.score > $1.score })
        where !kept.contains(where: { intersectionOverUnion($0.box, bird.box) > 0.5 }) {
            kept.append(bird)
        }
        return kept
    }

    static func intersectionOverUnion(_ a: CGRect, _ b: CGRect) -> Double {
        let overlap = a.intersection(b)
        guard !overlap.isNull else { return 0 }
        let shared = overlap.width * overlap.height
        return shared / (a.width * a.height + b.width * b.height - shared)
    }

    /// `boxes` holds centre x, centre y, width, height per query, in step with `scores`. DETR-style
    /// models are trained to predict each object once, so there's no overlap suppression. That
    /// relies on `BirdDetectorInput`'s exact preprocessing: a CGContext-resized input did report
    /// one egret twice.
    static func birds(scores: [Float], boxes: [Float], minimumScore: Float) -> [DetectedBird] {
        scores.indices
            .filter { scores[$0] >= minimumScore }
            .map { query in
                let (centreX, centreY, width, height) = (
                    Double(boxes[query * 4]), Double(boxes[query * 4 + 1]),
                    Double(boxes[query * 4 + 2]), Double(boxes[query * 4 + 3]))
                return DetectedBird(
                    score: scores[query],
                    box: CGRect(x: centreX - width / 2, y: centreY - height / 2, width: width, height: height))
            }
            .sorted { $0.score > $1.score }
    }

    private func loadedModel() async throws -> MLModel {
        if let model { return model }
        let loaded = try await CompiledModelCache.load(
            package: directory.appendingPathComponent(Self.modelFileName), compiledDirectory: compiledDirectory)
        model = loaded
        return loaded
    }

    /// The fp16 outputs, read element by element so the storage type doesn't matter.
    private static func floats(_ array: MLMultiArray) -> [Float] {
        (0..<array.count).map { array[$0].floatValue }
    }
}
