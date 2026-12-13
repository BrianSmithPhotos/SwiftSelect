import Foundation

/// Pure, network/database-free helpers for turning eBird data into what
/// `AISuggestionService.buildUserPrompt` actually needs: a county name resolved to eBird's opaque
/// region code, and a capped candidate-list string. Split out from `EBirdSpeciesListService`/
/// `EBirdCache` so this formatting logic can be unit-tested without mocking a network or a GRDB
/// database.
public enum EBirdCandidateFormatting {
    private static let strippedSuffixes = [" county", " parish", " borough"]

    /// Matches a reverse-geocoded county name (e.g. "Marin County") against eBird's subnational2
    /// region list for the parent state, stripping the common US county-equivalent suffixes
    /// case-insensitively before comparing, since eBird's `name` field omits them (e.g. "Marin", not
    /// "Marin County").
    public static func matchRegion(
        countyName: String, in regions: [EBirdSubnationalRegion]
    ) -> EBirdSubnationalRegion? {
        let normalizedTarget = normalize(countyName)
        guard !normalizedTarget.isEmpty else { return nil }
        return regions.first { normalize($0.name) == normalizedTarget }
    }

    /// A taxonomy older than the region list it decodes is stale whatever its age: a list fetched
    /// after an eBird revision uses the new codes, which the old taxonomy names wrongly or files as
    /// a subspecies group (2026: `willet3` was "Willet (Western)", an issf, and is now Prairie
    /// Willet, a species), so the split species drops out of the candidate list.
    public static func isTaxonomyStale(
        taxonomyFetchedAt: Date?, regionListFetchedAt: Date, maxAge: TimeInterval, now: Date = Date()
    ) -> Bool {
        guard let taxonomyFetchedAt else { return true }
        return taxonomyFetchedAt < regionListFetchedAt || now.timeIntervalSince(taxonomyFetchedAt) >= maxAge
    }

    /// eBird's recent-observations window, in days: the endpoint's maximum.
    public static let recentSightingsDays = 30

    /// Whether the recent-sightings list describes the season a photo was taken in. That list
    /// always covers the 30 days before now, so it only fits a photo taken inside that window. An
    /// older photo, or one with no capture time, keeps the all-time list.
    public static func usesRecentSightings(captureTimestampUTC: Int?, now: Date = Date()) -> Bool {
        guard let captureTimestampUTC else { return false }
        let age = now.timeIntervalSince1970 - TimeInterval(captureTimestampUTC)
        return age >= 0 && age <= TimeInterval(recentSightingsDays) * 24 * 60 * 60
    }

    private static func normalize(_ name: String) -> String {
        var lowercased = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for suffix in strippedSuffixes where lowercased.hasSuffix(suffix) {
            lowercased.removeLast(suffix.count)
        }
        return lowercased.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Builds the "Common Name (Genus species)" candidate list `AISuggestionService` appends to its
    /// prompt — filtered to real, nameable species (`category == "species"`), sorted alphabetically
    /// by common name for a deterministic/reviewable prompt, and capped at `limit` entries as a
    /// safety valve against prompt-token growth (a state-level fallback region list can exceed 1,000
    /// species codes; see `docs/MLX_PROVIDER.md`/CLAUDE.md hardware notes for why local-model context
    /// size is worth protecting).
    public static func buildCandidateList(
        speciesCodes: [String], taxonomy: [EBirdTaxonEntry], limit: Int
    ) -> String {
        let codeSet = Set(speciesCodes)
        let matched = taxonomy.filter { codeSet.contains($0.speciesCode) && $0.category == "species" }
        let sorted = matched.sorted { $0.commonName < $1.commonName }
        return sorted.prefix(limit)
            .map { "\($0.commonName) (\($0.scientificName))" }
            .joined(separator: ", ")
    }

    /// Like `buildCandidateList` but common names only (no "(Scientific name)"), roughly halving the
    /// prompt size — for small on-device models where the full list bloats the prompt and slows
    /// generation. Safe to drop the scientific names from the prompt because the binomial is attached
    /// afterward by `attachScientificNames`, a deterministic lookup rather than something the model
    /// has to reproduce.
    public static func buildCommonNameList(
        speciesCodes: [String], taxonomy: [EBirdTaxonEntry], limit: Int
    ) -> String {
        let codeSet = Set(speciesCodes)
        let matched = taxonomy.filter { codeSet.contains($0.speciesCode) && $0.category == "species" }
        return matched.sorted { $0.commonName < $1.commonName }
            .prefix(limit)
            .map(\.commonName)
            .joined(separator: ", ")
    }

    /// Common name (eBird's casing) -> scientific name, for the region's real species — the lookup table
    /// used to attach a Latin binomial to whatever common name the model produced, deterministically,
    /// rather than relying on a small model to recall/format it (which it does unreliably).
    public static func scientificNameByCommonName(
        speciesCodes: [String], taxonomy: [EBirdTaxonEntry]
    ) -> [String: String] {
        let codeSet = Set(speciesCodes)
        var map: [String: String] = [:]
        for entry in taxonomy where codeSet.contains(entry.speciesCode) && entry.category == "species" {
            map[entry.commonName] = entry.scientificName
        }
        return map
    }

    /// Post-hoc validation of a guided provider's typed `species` guess against the photo's eBird
    /// region: returns the matching Latin binomial when `species`' common name is a real species
    /// recorded in that region, else `nil`. This is the guardrail the up-front candidate list used to
    /// provide — `FoundationModelsProvider` can't fit that list in its small context window, so it
    /// guesses species from free recall and readily emits an out-of-region (or outright non-existent,
    /// e.g. "American Goldeneye") name. Checking the guess against authoritative regional data *after*
    /// generation lets the caller keep only the ones that hold up, at zero prompt-token cost.
    ///
    /// Match is case-insensitive on the exact common name — deliberately stricter than
    /// `attachScientificNames`' whole-word/plural search, because here a false accept promotes a
    /// hallucinated ID into trusted metadata, so an exact regional name is the bar.
    public static func regionalScientificName(
        forSpecies species: String, scientificNameByCommonName: [String: String]
    ) -> String? {
        let key = species.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return nil }
        return scientificNameByCommonName.first { $0.key.caseInsensitiveCompare(key) == .orderedSame }?.value
    }

    /// A model trained before an eBird split names the bird by its old, lumped species, ignoring
    /// the candidate list: "Willet (Tringa semipalmata)" in Marin, which since 2026 holds only
    /// Prairie Willet (Tringa inornata). When the description pairs a name with a binomial the
    /// region doesn't have, and that name is the tail of exactly one regional species name, both
    /// are rewritten to that species in the description and the keywords. The binomial is the
    /// guard: it shows the model was naming a species, so a casual "a sandpiper" is never touched.
    /// Run before `attachScientificNames`, which then finds the regional name already in place.
    public static func resolveSplitSpecies(
        description: String, keywords: [String], scientificNameByCommonName: [String: String]
    ) -> (description: String, keywords: [String]) {
        let regionalBinomials = Set(scientificNameByCommonName.values.map { $0.lowercased() })
        let commonNames = Array(scientificNameByCommonName.keys)

        for match in description.matches(of: #/\((?<binomial>[A-Z][a-z]+ [a-z-]+)\)/#) {
            let oldBinomial = String(match.binomial)
            guard !regionalBinomials.contains(oldBinomial.lowercased()),
                let split = splitSpecies(namedBefore: match.range.lowerBound, in: description, commonNames: commonNames),
                let newBinomial = scientificNameByCommonName[split.commonName]
            else { continue }

            // The binomial sits after the name, so replacing it first leaves the name's range valid.
            var newDescription = description
            newDescription.replaceSubrange(match.range, with: "(\(newBinomial))")
            newDescription.replaceSubrange(split.phraseRange, with: split.commonName)

            let oldName = String(description[split.phraseRange])
            let newKeywords = keywords.map { keyword -> String in
                if keyword.caseInsensitiveCompare(oldBinomial) == .orderedSame { return newBinomial }
                if keyword.caseInsensitiveCompare(oldName) == .orderedSame { return split.commonName }
                return keyword
            }
            return (newDescription, newKeywords)
        }
        return (description, keywords)
    }

    /// The single regional species whose name ends with the last one to three words before `end`,
    /// trying the longest phrase first. Nil when the phrase already is a regional name (the model
    /// named a local species, so this isn't a split) or when no length gives exactly one match.
    private static func splitSpecies(
        namedBefore end: String.Index, in text: String, commonNames: [String]
    ) -> (phraseRange: Range<String.Index>, commonName: String)? {
        let before = text[..<end]
        let words = before.ranges(of: #/[A-Za-z'-]+/#)
        guard let lastWord = words.last,
            before[lastWord.upperBound...].allSatisfy(\.isWhitespace)
        else { return nil }

        for count in stride(from: min(3, words.count), through: 1, by: -1) {
            let phraseRange = words[words.count - count].lowerBound..<lastWord.upperBound
            let phrase = text[phraseRange].lowercased()
            if commonNames.contains(where: { $0.lowercased() == phrase }) { return nil }
            let matches = commonNames.filter { $0.lowercased().hasSuffix(" " + phrase) }
            if matches.count == 1 { return (phraseRange, matches[0]) }
        }
        return nil
    }

    /// Attaches Latin binomials to whatever species the model actually identified, deterministically.
    /// Searches the model's `description` and the user's `trustedKeywords` (their pre-existing,
    /// hand-confirmed keywords) for region-species common names — as a **whole word**,
    /// case-insensitively. For every match, the scientific name is appended to `keywords`; and the
    /// first (longest, most specific) common name found in the *description* also gets its binomial
    /// inserted inline (" (Scientific name)"). De-duplicated against existing keywords.
    ///
    /// The model's own freshly-generated `keywords` are deliberately **not** searched: a small model
    /// given a long candidate list will sometimes drop a list species into its keywords that isn't the
    /// actual subject (an unidentified heron once picked up "Acorn Woodpecker"), and certifying that
    /// with a binomial would launder a hallucination into authoritative-looking metadata. Only the
    /// description (the model's stated ID), the optional typed `species` field (a structured provider's
    /// stated ID — see `FoundationModelsProvider`; empty for the others), and the user's trusted
    /// keywords drive matching. The typed `species` is grouped with the description rather than the
    /// fresh keywords precisely because it is a committed identification, not an incidental term.
    ///
    /// Whole-word matching is likewise load-bearing: substring matching once inserted a wrong binomial
    /// (a short common name hiding inside other prose). If the model used a descriptive phrase ("white
    /// egret") rather than an exact common name ("Great Egret"), nothing matches — a safe miss, never a
    /// wrong hit.
    public static func attachScientificNames(
        description: String, keywords: [String], trustedKeywords: [String], species: String = "",
        scientificNameByCommonName: [String: String]
    ) -> (description: String, keywords: [String]) {
        guard !scientificNameByCommonName.isEmpty else { return (description, keywords) }
        let commonNamesLongestFirst = scientificNameByCommonName.keys.sorted { $0.count > $1.count }
        let searchText = ([description, species] + trustedKeywords).joined(separator: "\n")

        var newDescription = description
        var newKeywords = keywords
        var descriptionInsertionDone = false

        for commonName in commonNamesLongestFirst {
            guard let scientificName = scientificNameByCommonName[commonName] else { continue }
            // Trailing `s?` lets a plural/flock mention ("Ruddy Turnstones", "Mallards") match the
            // singular eBird common name; still whole-word anchored, so no substring false matches.
            let wholeWord = "\\b" + NSRegularExpression.escapedPattern(for: commonName) + "s?\\b"
            guard searchText.range(of: wholeWord, options: [.regularExpression, .caseInsensitive]) != nil
            else { continue }

            if !newKeywords.contains(where: { $0.caseInsensitiveCompare(scientificName) == .orderedSame }) {
                newKeywords.append(scientificName)
            }

            if !descriptionInsertionDone,
                newDescription.range(of: scientificName, options: .caseInsensitive) == nil,
                let range = newDescription.range(
                    of: wholeWord, options: [.regularExpression, .caseInsensitive])
            {
                newDescription.insert(contentsOf: " (\(scientificName))", at: range.upperBound)
                descriptionInsertionDone = true
            }
        }
        return (newDescription, newKeywords)
    }
}
