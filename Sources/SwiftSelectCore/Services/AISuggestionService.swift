import CoreGraphics
import Foundation
import os

/// Backend-agnostic prompting/parsing layer for docs/SPEC.md §6 — takes any `AIProvider` so adding
/// a second backend never touches this file. Ported from the Python reference app's
/// `services/ai_suggestion_service.py`, extended beyond what SPEC.md §6 asks for.
///
/// Callers are expected to run `SubjectIsolationService` on the source image first (the caller does
/// this, rather than `suggest()`, so the isolated crop can be shown in the UI immediately, before the
/// VLM round-trip completes — see `SourceBrowserViewModel.suggestAI()`). `suggest()` runs
/// `SceneTriageService`'s free, on-device classification on whatever `image` it's given, but only to
/// pick the description word limit and the `sceneCategory` tag surfaced in the UI. The species-ID
/// instructions in `buildUserPrompt` are phrased conditionally ("if the subject is a bird...") and
/// sent on every request regardless of triage, because Vision's "bird" confidence on confirmed,
/// well-cropped birds has been observed ranging from 0.08 to 0.44 depending on head/pose visibility —
/// there's no threshold that reliably separates real birds from background scenes, so identification
/// accuracy isn't worth gating on it. Not part of SPEC.md/the Python reference app; added to improve
/// wildlife/plant identification accuracy (e.g. small VLMs conflating similar-looking species) beyond
/// what a single generic prompt gets.
/// Which prompt variant `AISuggestionService` builds. `.full` is the original prompt, written for
/// capable models (all Mac/OpenRouter models, and the Mac app always uses it). `.compact` is a
/// pared-down variant for small on-device models (e.g. FastVLM-0.5B) that otherwise misbehave on the
/// full prompt — they echo its JSON example's placeholder keywords verbatim and don't honor its
/// "if the subject is a bird…" conditional (bird-ID'ing non-wildlife). The iPad selects `.compact`
/// per-model; see `PhotoBrowserViewModel.compactPromptModels`.
///
/// `.guided` is for `FoundationModelsProvider`, whose `@Generable` schema *guarantees* a
/// well-formed `{description, keywords, species}` result — so it drops the "Return only strict JSON"
/// framing (which would make guided generation emit JSON text into a string field) and instead adds
/// a line telling the model to fill the typed `species` field. All the substantive
/// context/species-ID guidance is shared verbatim with `.full` via `contextLines`.
public enum PromptProfile {
    case full
    case compact
    case guided
}

public struct AISuggestionService {
    public init() {}

    private static let systemPrompt =
        "You are a photography metadata assistant. Return only strict JSON with keys description and keywords."
    private static let primaryCompressionQuality: CGFloat = 0.85
    private static let timeoutRetryCropScale: CGFloat = 0.5
    private static let logger = Logger(subsystem: "SwiftSelect", category: "AISuggestion")

    /// Sends `image` (the capture-set's AI-source representative) to `provider`/`model`, retrying
    /// once with a center-cropped, lower-effort request if the primary attempt times out or comes
    /// back empty (docs/SPEC.md §6's fallback chain). A retry failure, or any error other than a
    /// timeout/empty response, propagates directly — a real parse/provider error isn't worth
    /// burning a second request on. `birdCandidateSpecies` is `SourceBrowserViewModel`'s eBird
    /// region-species candidate list (see `EBirdCandidateFormatting`) — when non-empty, it gives the
    /// model a verified list of species actually recorded near the photo's GPS fix, rather than
    /// relying on free recall for the Latin binomial.
    public func suggest(
        provider: AIProvider, model: String, image: CGImage, existingDescription: String,
        existingKeywords: String, locationContext: String = "", birdCandidateSpecies: String = "",
        promptProfile: PromptProfile = .full, birdCandidatesAreCommonNamesOnly: Bool = false,
        identifiedBirds: [String] = []
    ) async throws -> AISuggestionResult {
        try await provider.ensureVisionCapable(model: model)

        let category = SceneTriageService.classify(image)
        let userPrompt = Self.buildUserPrompt(
            existingDescription: existingDescription, existingKeywords: existingKeywords,
            locationContext: locationContext, category: category,
            birdCandidateSpecies: birdCandidateSpecies, promptProfile: promptProfile,
            birdCandidatesAreCommonNamesOnly: birdCandidatesAreCommonNamesOnly,
            identifiedBirds: identifiedBirds)

        do {
            var result = try await requestAndParse(
                provider: provider, model: model, image: image, userPrompt: userPrompt, think: true)
            result.sceneCategory = category
            result.evaluatedImage = image
            return result
        } catch let error as AISuggestionError where error == .timeout || error == .emptyResponse {
            guard let cropped = ImageEncoding.centerCrop(image, scale: Self.timeoutRetryCropScale)
            else { throw error }
            var retryResult = try await requestAndParse(
                provider: provider, model: model, image: cropped, userPrompt: userPrompt, think: false)
            retryResult.timeoutRetryAttempted = true
            retryResult.timeoutRetrySucceeded = true
            retryResult.sceneCategory = category
            retryResult.evaluatedImage = cropped
            return retryResult
        }
    }

    private func requestAndParse(
        provider: AIProvider, model: String, image: CGImage, userPrompt: String, think: Bool
    ) async throws -> AISuggestionResult {
        guard
            let jpegData = ImageEncoding.jpegData(
                from: image, compressionQuality: Self.primaryCompressionQuality)
        else { throw AISuggestionError.provider("Could not encode image for AI request") }
        let base64 = jpegData.base64EncodedString()

        let start = Date()
        let responseText = try await provider.chat(
            model: model, systemPrompt: Self.systemPrompt, userPrompt: userPrompt,
            imagePayloads: [base64], think: think)
        Self.logger.log(
            "AI suggestion request: elapsed=\(Date().timeIntervalSince(start), privacy: .public)s imageBytes=\(jpegData.count, privacy: .public)"
        )

        guard let result = Self.parse(responseText) else { throw AISuggestionError.emptyResponse }
        return result
    }

    /// Bird/flower descriptions get more room than the generic 30-word limit to fit a Latin binomial
    /// and a look-alike-species caveat — still well under IPTC `Caption-Abstract`'s legacy 2000-byte
    /// cap (the binding limit, since `ExifToolClient` writes the same string there and to
    /// `XMP-dc:Description`, which has no defined length limit of its own).
    private static let categorizedDescriptionWordLimit = 60
    private static let genericDescriptionWordLimit = 30

    public static func buildUserPrompt(
        existingDescription: String, existingKeywords: String, locationContext: String,
        category: SceneCategory, birdCandidateSpecies: String = "", promptProfile: PromptProfile = .full,
        birdCandidatesAreCommonNamesOnly: Bool = false, identifiedBirds: [String] = []
    ) -> String {
        let identifiedBirdLine = identifiedBirds.isEmpty ? "" : "\n" + identifiedBirdInstruction(identifiedBirds)
        switch promptProfile {
        case .full:
            return fullUserPrompt(
                existingDescription: existingDescription, existingKeywords: existingKeywords,
                locationContext: locationContext, category: category,
                birdCandidateSpecies: birdCandidateSpecies,
                birdCandidatesAreCommonNamesOnly: birdCandidatesAreCommonNamesOnly) + identifiedBirdLine
        case .compact:
            return compactUserPrompt(
                existingDescription: existingDescription, existingKeywords: existingKeywords,
                locationContext: locationContext, category: category,
                birdCandidateSpecies: birdCandidateSpecies,
                birdCandidatesAreCommonNamesOnly: birdCandidatesAreCommonNamesOnly)
                + (identifiedBirds.isEmpty ? "" : "\n" + compactIdentifiedBirdInstruction(identifiedBirds))
        case .guided:
            return guidedUserPrompt(
                existingDescription: existingDescription, existingKeywords: existingKeywords,
                locationContext: locationContext, category: category,
                birdCandidateSpecies: birdCandidateSpecies,
                birdCandidatesAreCommonNamesOnly: birdCandidatesAreCommonNamesOnly) + identifiedBirdLine
        }
    }

    /// `BirdIdentificationService`'s confident picks, each "Common Name (Scientific name)". Sent last
    /// so it reads as the final word after the long candidate list. The way out is limited to
    /// "clearly a different kind of bird": the classifier beats the LLMs on look-alikes, which is
    /// exactly where an LLM would otherwise talk itself out of it. Several species mean a mixed group,
    /// each bird named on its own; a bird too small to name may be missing from the list.
    static func identifiedBirdInstruction(_ identifiedBirds: [String]) -> String {
        let intro = "A specialist bird classifier, run on this photo against the birds recently reported at this location, "
        guard identifiedBirds.count > 1 else {
            return intro + "identified the main bird as \(identifiedBirds.joined()). Treat this as the correct "
                + "species: use this exact common and scientific name in the description and keywords, "
                + "ahead of any species in the list above, and do not second-guess it between "
                + "look-alikes. Only depart from it if the photo clearly shows a different kind of bird "
                + "altogether."
        }
        return intro + "identified these species among the birds: \(spokenList(identifiedBirds)). Treat these as "
            + "the correct species: use these exact common and scientific names in the description and "
            + "keywords, ahead of any species in the list above, and do not second-guess them between "
            + "look-alikes. Only depart from one if the photo clearly shows a different kind of bird "
            + "altogether."
    }

    /// The same for `.compact`'s small on-device models: short and direct, since they follow a
    /// plain order better than a nuanced one. Given common names only, like that profile's
    /// candidate list; `attachScientificNames` adds the binomials afterwards.
    static func compactIdentifiedBirdInstruction(_ identifiedBirds: [String]) -> String {
        guard identifiedBirds.count > 1 else {
            return "A bird classifier identified the bird as \(identifiedBirds.joined()). Use this exact species name."
        }
        return "A bird classifier identified the birds as \(spokenList(identifiedBirds)). Use these exact species names."
    }

    /// "A, B and C". Written out rather than `ListFormatter`, which follows the user's locale while
    /// the rest of the prompt is fixed English.
    static func spokenList(_ items: [String]) -> String {
        guard let last = items.last, items.count > 1 else { return items.joined() }
        return items.dropLast().joined(separator: ", ") + " and " + last
    }

    /// The original prompt, unchanged — the only variant capable models (Mac/OpenRouter) use. Species-ID
    /// instructions are sent on every request regardless of triage category (see this type's doc comment
    /// for why gating on Vision's bird confidence was rejected for capable models).
    private static func fullUserPrompt(
        existingDescription: String, existingKeywords: String, locationContext: String,
        category: SceneCategory, birdCandidateSpecies: String, birdCandidatesAreCommonNamesOnly: Bool = false
    ) -> String {
        let descriptionWordLimit =
            category == .other ? genericDescriptionWordLimit : categorizedDescriptionWordLimit
        var lines = [
            "Describe this photograph for photo metadata.",
            "Return only strict JSON: {\"description\": \"...\", \"keywords\": [\"k1\", \"k2\"]}.",
            "Description: at most \(descriptionWordLimit) words, plain English, no markdown.",
            "Keywords: 10 to 15 lowercase keywords, most specific/identifying terms first.",
            "If the primary subject is a bird, identify the species as precisely as you can and "
                + "include its Latin binomial (genus species) in the description. If more than one "
                + "species is plausible, name the most likely one and mention the field mark "
                + "(plumage, bill shape, size, etc.) that distinguishes it from the next most likely "
                + "look-alike.",
            "If the primary subject is a flower or flowering plant, identify the species as "
                + "precisely as you can and include its Latin binomial (genus species) in the "
                + "description. If more than one species is plausible, name the most likely one and "
                + "mention the distinguishing feature (petal count/shape, color pattern, leaf form, "
                + "etc.).",
            "For any species identification: only give a Latin binomial that is a real, correctly "
                + "spelled genus and species you are confident applies to what's shown — never invent "
                + "one or blend genus/species names from different candidates. If you cannot "
                + "confidently identify the exact species, say so in the description (e.g. name the "
                + "family or genus, or say the exact species is uncertain) instead of guessing a "
                + "specific binomial.",
        ]
        lines.append(
            contentsOf: contextLines(
                existingDescription: existingDescription, existingKeywords: existingKeywords,
                locationContext: locationContext, birdCandidateSpecies: birdCandidateSpecies,
                birdCandidatesAreCommonNamesOnly: birdCandidatesAreCommonNamesOnly))
        return lines.joined(separator: "\n")
    }

    /// The `FoundationModelsProvider` variant — same substance as `.full`, but with the JSON-format
    /// framing replaced by a single line pointing at the typed `species` field, since the
    /// `@Generable` schema already guarantees the `{description, keywords, species}` shape. The
    /// species-ID precision block (real binomials only; put the binomial in the description) is kept:
    /// the typed `species` field carries the common name, but the binomial still belongs in the prose
    /// for plants, where there's no eBird lookup to attach it.
    private static func guidedUserPrompt(
        existingDescription: String, existingKeywords: String, locationContext: String,
        category: SceneCategory, birdCandidateSpecies: String, birdCandidatesAreCommonNamesOnly: Bool = false
    ) -> String {
        let descriptionWordLimit =
            category == .other ? genericDescriptionWordLimit : categorizedDescriptionWordLimit
        var lines = [
            "Describe this photograph for photo metadata.",
            "Description: at most \(descriptionWordLimit) words, plain English, no markdown.",
            "Keywords: 10 to 15 lowercase keywords, most specific/identifying terms first.",
            "If the primary subject is a bird or flowering plant that you can confidently identify, "
                + "put its exact common name in the species field; if you are unsure of the exact "
                + "species, leave the species field empty rather than guessing.",
            "If the primary subject is a bird, identify the species as precisely as you can and "
                + "include its Latin binomial (genus species) in the description. If more than one "
                + "species is plausible, name the most likely one and mention the field mark "
                + "(plumage, bill shape, size, etc.) that distinguishes it from the next most likely "
                + "look-alike.",
            "If the primary subject is a flower or flowering plant, identify the species as "
                + "precisely as you can and include its Latin binomial (genus species) in the "
                + "description. If more than one species is plausible, name the most likely one and "
                + "mention the distinguishing feature (petal count/shape, color pattern, leaf form, "
                + "etc.).",
            "For any species identification: only give a Latin binomial that is a real, correctly "
                + "spelled genus and species you are confident applies to what's shown — never invent "
                + "one or blend genus/species names from different candidates. If you cannot "
                + "confidently identify the exact species, say so in the description (e.g. name the "
                + "family or genus, or say the exact species is uncertain) instead of guessing a "
                + "specific binomial.",
        ]
        lines.append(
            contentsOf: contextLines(
                existingDescription: existingDescription, existingKeywords: existingKeywords,
                locationContext: locationContext, birdCandidateSpecies: birdCandidateSpecies,
                birdCandidatesAreCommonNamesOnly: birdCandidatesAreCommonNamesOnly))
        return lines.joined(separator: "\n")
    }

    /// The existing-context/location/eBird-candidate tail shared verbatim by `.full` and `.guided`
    /// (the two profiles for capable models). `.compact` keeps its own terser wording.
    private static func contextLines(
        existingDescription: String, existingKeywords: String, locationContext: String,
        birdCandidateSpecies: String, birdCandidatesAreCommonNamesOnly: Bool
    ) -> [String] {
        var lines: [String] = []
        let trimmedDescription = existingDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedDescription.isEmpty {
            lines.append("Existing description for context (may be outdated): \(trimmedDescription)")
        }
        let trimmedKeywords = existingKeywords.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedKeywords.isEmpty {
            lines.append(
                "Existing keywords already identified for this photo — treat these as a strong, "
                    + "trusted guide (the user has already confirmed them, often from an easier photo "
                    + "of the same subject) and prefer them over an independent guess unless what's "
                    + "shown clearly contradicts them: " + trimmedKeywords)
            // The keywords are also the user's way of pointing at something they want written up — a
            // named subject or object they've spotted in the frame. Without this the model treats them
            // as keyword-list input only and can return a description that never mentions them.
            lines.append(
                "If one of those keywords names something you can actually see in the frame — a "
                    + "subject, an object, a place — mention it in the description as well, not just in "
                    + "the keywords: the user added it because it matters to this photo. Say nothing "
                    + "about a keyword you cannot see in the image.")
        }
        let trimmedLocation = locationContext.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedLocation.isEmpty {
            lines.append(
                "Location context (use to improve wildlife/plant identification and habitat "
                    + "plausibility; you may mention city/county/state in the description if it helps): "
                    + trimmedLocation)
            lines.append(
                "If the primary subject is a bird or flower, given that location, strongly prefer a "
                    + "species that is native to or commonly recorded in that region over a visually "
                    + "similar species that isn't found there — only name the non-local species if "
                    + "field marks clearly rule out the locally expected one.")
        }
        let trimmedBirdCandidates = birdCandidateSpecies.trimmingCharacters(
            in: .whitespacesAndNewlines)
        if !trimmedBirdCandidates.isEmpty {
            if birdCandidatesAreCommonNamesOnly {
                lines.append(
                    "If the primary subject is a bird, prefer a species from this list of birds "
                        + "recorded at this location, named by its exact common name as given (do not "
                        + "write a scientific name — it is added automatically). Only name a species if "
                        + "the bird's visible features support it; if you are unsure, describe the bird "
                        + "generally (size, colour, type) without naming any species: "
                        + trimmedBirdCandidates)
            } else {
                lines.append(
                    "If the primary subject is a bird, it has been verified as ever recorded in this "
                        + "location's eBird region. Strongly prefer a species from this list, using its "
                        + "exact common and scientific name as given, over any other species: "
                        + trimmedBirdCandidates)
            }
        }
        return lines
    }

    /// Pared-down prompt for small on-device models (e.g. FastVLM-0.5B). Two deliberate differences
    /// from `fullUserPrompt`: (1) the JSON format is described in words with **no example values**, so
    /// a small model can't echo a `["k1","k2"]` placeholder verbatim; (2) the species-ID blocks are
    /// **gated on the triage `category`** rather than sent always — a small model over-applies the
    /// "if it's a bird…" conditional and bird-IDs non-wildlife subjects. Vision triage can miss a
    /// genuine bird, but for small models a missed species ask is a better failure than fabricated
    /// bird descriptions of bridges. Location/existing-context lines are kept (small models still use
    /// them), just terser.
    private static func compactUserPrompt(
        existingDescription: String, existingKeywords: String, locationContext: String,
        category: SceneCategory, birdCandidateSpecies: String, birdCandidatesAreCommonNamesOnly: Bool = false
    ) -> String {
        let descriptionWordLimit =
            category == .other ? genericDescriptionWordLimit : categorizedDescriptionWordLimit
        let isBird = category == .bird
        let isFlower = category == .flower
        var lines = [
            "Describe this photograph for photo metadata.",
            "Return only a JSON object with two fields: \"description\" (a string) and \"keywords\" "
                + "(an array of lowercase strings). Output nothing else.",
            "Description: at most \(descriptionWordLimit) words, plain English, no markdown.",
            "Keywords: 10 to 15 specific lowercase keywords for what is actually shown, most "
                + "identifying first.",
        ]
        // Phrased as imperatives, not declaratives ("This is a bird…"): a small model will echo a
        // declarative sentence back as its description verbatim.
        if isBird {
            lines.append(
                "Name the bird's species and its Latin binomial (genus species) in the description. If "
                    + "unsure between look-alikes, give the most likely and mention the distinguishing "
                    + "field mark.")
        }
        if isFlower {
            lines.append(
                "Name the plant's species and its Latin binomial (genus species) in the description. If "
                    + "unsure, give the most likely and mention the distinguishing feature.")
        }
        if isBird || isFlower {
            lines.append(
                "Only give a Latin binomial you are confident is real and correctly spelled. If you "
                    + "cannot identify the exact species, say so (name the genus or family) instead of "
                    + "guessing.")
        }
        let trimmedDescription = existingDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedDescription.isEmpty {
            lines.append("Existing description for context (may be outdated): \(trimmedDescription)")
        }
        let trimmedKeywords = existingKeywords.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedKeywords.isEmpty {
            lines.append("Existing keywords to prefer unless clearly wrong: \(trimmedKeywords)")
        }
        let trimmedLocation = locationContext.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedLocation.isEmpty {
            lines.append(
                "Location context (you may mention city/county/state in the description if it helps): "
                    + trimmedLocation)
            if isBird || isFlower {
                lines.append(
                    "Given that location, prefer a species native to or commonly recorded there over a "
                        + "similar species not found there, unless field marks clearly rule it out.")
            }
        }
        let trimmedBirdCandidates = birdCandidateSpecies.trimmingCharacters(
            in: .whitespacesAndNewlines)
        if isBird, !trimmedBirdCandidates.isEmpty {
            if birdCandidatesAreCommonNamesOnly {
                lines.append(
                    "Prefer a species from this local-birds list, by its exact common name only (no "
                        + "scientific name). Only name a species if sure; if unsure, describe the bird "
                        + "generally without naming a species: " + trimmedBirdCandidates)
            } else {
                lines.append(
                    "Prefer a species from this verified local list, using its exact common and "
                        + "scientific name as given: " + trimmedBirdCandidates)
            }
        }
        return lines.joined(separator: "\n")
    }

    /// Strips Markdown code fences, tries a direct JSON parse, then falls back to extracting the
    /// first `{...}` region via regex — mirrors the Python reference app's resilient parser, since
    /// local models don't always honor "JSON only" instructions cleanly.
    public static func parse(_ text: String) -> AISuggestionResult? {
        guard let jsonObject = extractJSONObject(from: text) else { return nil }
        guard
            let description = (jsonObject["description"] as? String)?.trimmingCharacters(
                in: .whitespacesAndNewlines),
            !description.isEmpty
        else { return nil }
        let keywords = normalizeKeywords(jsonObject["keywords"])
        guard !keywords.isEmpty else { return nil }
        // Optional: only `FoundationModelsProvider` (its `@Generable` schema) emits `species`; every
        // other provider omits it, so it stays empty and the eBird enrichment simply finds nothing to
        // key off.
        let species = (jsonObject["species"] as? String)?.trimmingCharacters(
            in: .whitespacesAndNewlines) ?? ""
        return AISuggestionResult(description: description, keywords: keywords, species: species)
    }

    private static func extractJSONObject(from text: String) -> [String: Any]? {
        let stripped = stripCodeFences(text)
        if let data = stripped.data(using: .utf8),
            let parsed = try? JSONSerialization.jsonObject(with: data),
            let object = parsed as? [String: Any]
        {
            return object
        }
        guard
            let range = stripped.range(of: "(?s)\\{.*\\}", options: .regularExpression)
        else { return nil }
        guard let data = String(stripped[range]).data(using: .utf8) else { return nil }
        guard let parsed = try? JSONSerialization.jsonObject(with: data) else { return nil }
        return parsed as? [String: Any]
    }

    private static func stripCodeFences(_ text: String) -> String {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("```") else { return trimmed }
        trimmed.removeFirst(3)
        if let newlineIndex = trimmed.firstIndex(of: "\n") {
            trimmed = String(trimmed[trimmed.index(after: newlineIndex)...])
        }
        if trimmed.hasSuffix("```") {
            trimmed.removeLast(3)
        }
        return trimmed.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func normalizeKeywords(_ raw: Any?) -> [String] {
        let candidates: [String]
        if let array = raw as? [Any] {
            candidates = array.compactMap { $0 as? String }
        } else if let text = raw as? String {
            candidates = text.split(whereSeparator: { $0 == "," || $0 == "\n" }).map(String.init)
        } else {
            candidates = []
        }
        var seenLowercased = Set<String>()
        var result: [String] = []
        for candidate in candidates {
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            guard !seenLowercased.contains(key) else { continue }
            seenLowercased.insert(key)
            result.append(trimmed)
        }
        return result
    }
}
