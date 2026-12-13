import CoreGraphics
import os

/// Two-stage bird ID: Vision decides whether there's a bird at all, then `BirdClassifier` picks the
/// species from the photo's seasonal eBird list. Vision is the gate because BioCLIP can't be one:
/// it scored a windsurfer 0.89 "bird". The result goes to the LLM prompt as a trusted ID, since
/// general LLMs repeatedly named Least Sandpipers on rocks as Surfbirds, turnstones and Dunlin
/// while BioCLIP got all six capture sets right.
public enum BirdIdentificationService {
    /// Non-birds on a real shoot scored exactly 0.00; birds on rocks 0.15 and up.
    static let birdGate: Float = 0.05
    /// The top species must hold most of the probability. Every correct pick so far scored 0.76 or
    /// more; below half the model is choosing between look-alikes and the LLM is left to decide.
    static let confidentProbability: Float = 0.5
    private static let logger = Logger(subsystem: "SwiftSelect", category: "BirdClassifier")

    /// The confident species pick, or nil when there's no bird, no confident pick, or no model.
    /// Never throws: a failed ID just means the prompt goes out without one.
    public static func identify(
        _ image: CGImage, speciesCodes: [String], classifier: BirdClassifier
    ) async -> BirdSpeciesScore? {
        guard !speciesCodes.isEmpty, classifier.isInstalled else { return nil }
        let birdConfidence = SceneTriageService.birdConfidence(in: image)
        guard birdConfidence >= birdGate else {
            logger.log("Bird ID skipped: Vision bird confidence \(birdConfidence, format: .fixed(precision: 2), privacy: .public)")
            return nil
        }
        do {
            let scores = try await classifier.classify(image, speciesCodes: speciesCodes)
            let top = scores.prefix(3)
                .map { "\($0.speciesCode)=\(String(format: "%.2f", $0.probability))" }
                .joined(separator: ", ")
            logger.log("Bird ID: vision=\(birdConfidence, format: .fixed(precision: 2), privacy: .public) species=\(speciesCodes.count, privacy: .public) top=\(top, privacy: .public)")
            return confidentPick(scores)
        } catch {
            logger.log("Bird ID failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    static func confidentPick(_ scores: [BirdSpeciesScore]) -> BirdSpeciesScore? {
        guard let top = scores.first, top.probability >= confidentProbability else { return nil }
        return top
    }
}
