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
    /// The top species must hold well over half the probability; below that the model is choosing
    /// between look-alikes and the LLM is left to decide. 0.5 let a backlit female Bufflehead
    /// through as Common Goldeneye 0.52. Across 113 birds on one shoot, the only correct picks
    /// under 0.6 were birds whose species another bird in the same frame already named.
    static let confidentProbability: Float = 0.6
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

    /// Each confident species in the frame, one pick per species, in detection order (best bird
    /// first). The detector finds the birds and each is classified on its own crop, so a mixed group
    /// is named bird by bird instead of blended: a heron and an egret in one whole-frame crop split
    /// BioCLIP 0.66/0.32, while each on its own scored 0.99 or more. The detector's score is the gate
    /// for these crops, since Vision's bird label fails on small ones (two coots scored 0.11 and
    /// 0.06). With no detector, or no bird it can see (too small at 640x640), this falls back to
    /// `identify`'s whole-frame pick.
    public static func identifyEach(
        _ image: CGImage, speciesCodes: [String], classifier: BirdClassifier, detector: BirdDetector?
    ) async -> [BirdSpeciesScore] {
        guard !speciesCodes.isEmpty, classifier.isInstalled else { return [] }
        guard let detector, detector.isInstalled else {
            return await identify(image, speciesCodes: speciesCodes, classifier: classifier).map { [$0] } ?? []
        }
        do {
            let birds = try await detector.detectInTiles(image)
            guard !birds.isEmpty else {
                logger.log("Bird ID: detector found no bird, trying the whole frame")
                return await identify(image, speciesCodes: speciesCodes, classifier: classifier).map { [$0] } ?? []
            }
            logger.log("Bird ID: image=\(image.width, privacy: .public)x\(image.height, privacy: .public) birds=\(birds.count, privacy: .public)")
            var picks: [BirdSpeciesScore] = []
            for bird in birds {
                var framings: [[BirdSpeciesScore]] = []
                for padding in cropPaddings {
                    guard let crop = image.cropping(to: cropRect(for: bird.box, in: image, padding: padding)) else { continue }
                    framings.append(try await classifier.classify(crop, speciesCodes: speciesCodes))
                }
                let scores = averaged(framings)
                let top = scores.first.map(described) ?? "none"
                let crops = framings.map { $0.first.map(described) ?? "none" }.joined(separator: " ")
                let boxText = [bird.box.minX, bird.box.minY, bird.box.width, bird.box.height]
                    .map { String(format: "%.3f", $0) }.joined(separator: ",")
                logger.log("Bird ID: detected=\(bird.score, format: .fixed(precision: 2), privacy: .public) top=\(top, privacy: .public) crops=\(crops, privacy: .public) box=\(boxText, privacy: .public)")
                if let pick = agreedPick(scores, framings: framings),
                    !picks.contains(where: { $0.speciesCode == pick.speciesCode }) {
                    picks.append(pick)
                }
            }
            return picks
        } catch {
            logger.log("Bird ID failed: \(error.localizedDescription, privacy: .public)")
            return []
        }
    }

    /// The size cap for `identifyEach`'s image: above any camera here, so it is the full frame
    /// (ImageIO does not upscale past it). A small bird has few pixels even then; from the 2048px
    /// AI preview a flying Least Sandpiper was 62px wide and read a steady, wrong Gadwal 0.55.
    public static let fullResolutionMaxPixelSize = 12_000

    /// Each bird is classified at these paddings (a fraction of its box, each side) and the scores
    /// averaged, so it is named only when the framings agree. One framing is not stable on an
    /// awkward pose: a preening Least Sandpiper read Surfbird 0.69 at no padding and Least Sandpiper
    /// 0.71 at 100%, while a clear bird gives the same answer at any of them.
    static let cropPaddings: [CGFloat] = [0.1, 0.25, 0.5]

    /// The detector's box (fractions of the frame) in pixels, padded each side, within the frame.
    static func cropRect(for box: CGRect, in image: CGImage, padding: CGFloat) -> CGRect {
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        let pixels = CGRect(x: box.minX * width, y: box.minY * height, width: box.width * width, height: box.height * height)
        return SubjectIsolationService.pad(pixels, by: padding, clampingTo: image).integral
    }

    /// The mean probability of each species across the framings, best first.
    static func averaged(_ framings: [[BirdSpeciesScore]]) -> [BirdSpeciesScore] {
        guard !framings.isEmpty else { return [] }
        var totals: [String: Float] = [:]
        for scores in framings {
            for score in scores { totals[score.speciesCode, default: 0] += score.probability }
        }
        return totals
            .map { BirdSpeciesScore(speciesCode: $0.key, probability: $0.value / Float(framings.count)) }
            .sorted { $0.probability > $1.probability }
    }

    /// `confidentPick` of the averaged scores, kept only when the widest crop (the last framing)
    /// also ranks it first. The wide crop sees the whole bird in its setting and was stable across
    /// decodes, while close crops of a backlit female Bufflehead read Common Goldeneye at 0.52 from
    /// the Mac's RAW decode and 0.67 from the iPad's, so no bar on the average alone held it.
    static func agreedPick(_ scores: [BirdSpeciesScore], framings: [[BirdSpeciesScore]]) -> BirdSpeciesScore? {
        guard let pick = confidentPick(scores),
            framings.last?.first?.speciesCode == pick.speciesCode
        else { return nil }
        return pick
    }

    private static func described(_ score: BirdSpeciesScore) -> String {
        "\(score.speciesCode)=\(String(format: "%.2f", score.probability))"
    }

    static func confidentPick(_ scores: [BirdSpeciesScore]) -> BirdSpeciesScore? {
        guard let top = scores.first, top.probability >= confidentProbability else { return nil }
        return top
    }
}
