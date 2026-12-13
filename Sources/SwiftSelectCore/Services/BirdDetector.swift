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
