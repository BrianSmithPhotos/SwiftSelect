import XCTest

@testable import SwiftSelect
@testable import SwiftSelectCore

final class EBirdCandidateFormattingTests: XCTestCase {
    // MARK: - isTaxonomyStale

    private let day: TimeInterval = 24 * 60 * 60
    private let now = Date(timeIntervalSince1970: 2_000_000_000)

    // MARK: - usesRecentSightings

    func testPhotoFromTodayUsesRecentSightings() {
        let capture = Int(now.timeIntervalSince1970 - 3600)
        XCTAssertTrue(EBirdCandidateFormatting.usesRecentSightings(captureTimestampUTC: capture, now: now))
    }

    func testPhotoThirtyDaysOldStillUsesRecentSightings() {
        let capture = Int(now.timeIntervalSince1970 - 30 * day)
        XCTAssertTrue(EBirdCandidateFormatting.usesRecentSightings(captureTimestampUTC: capture, now: now))
    }

    func testPhotoOlderThanThirtyDaysKeepsAllTimeList() {
        let capture = Int(now.timeIntervalSince1970 - 31 * day)
        XCTAssertFalse(EBirdCandidateFormatting.usesRecentSightings(captureTimestampUTC: capture, now: now))
    }

    /// A capture time ahead of the clock means a wrong camera clock or zone; the window says
    /// nothing reliable about it.
    func testPhotoFromTheFutureKeepsAllTimeList() {
        let capture = Int(now.timeIntervalSince1970 + day)
        XCTAssertFalse(EBirdCandidateFormatting.usesRecentSightings(captureTimestampUTC: capture, now: now))
    }

    func testPhotoWithoutCaptureTimeKeepsAllTimeList() {
        XCTAssertFalse(EBirdCandidateFormatting.usesRecentSightings(captureTimestampUTC: nil, now: now))
    }

    func testTaxonomyOlderThanRegionListIsStaleEvenWithinMaxAge() {
        XCTAssertTrue(
            EBirdCandidateFormatting.isTaxonomyStale(
                taxonomyFetchedAt: now - 66 * day, regionListFetchedAt: now, maxAge: 90 * day, now: now))
    }

    func testTaxonomyNewerThanRegionListAndWithinMaxAgeIsFresh() {
        XCTAssertFalse(
            EBirdCandidateFormatting.isTaxonomyStale(
                taxonomyFetchedAt: now - 1 * day, regionListFetchedAt: now - 2 * day, maxAge: 90 * day,
                now: now))
    }

    func testTaxonomyPastMaxAgeIsStale() {
        XCTAssertTrue(
            EBirdCandidateFormatting.isTaxonomyStale(
                taxonomyFetchedAt: now - 91 * day, regionListFetchedAt: now - 100 * day, maxAge: 90 * day,
                now: now))
    }

    func testMissingTaxonomyIsStale() {
        XCTAssertTrue(
            EBirdCandidateFormatting.isTaxonomyStale(
                taxonomyFetchedAt: nil, regionListFetchedAt: now, maxAge: 90 * day, now: now))
    }

    // MARK: - matchRegion

    func testMatchRegionStripsCountySuffixCaseInsensitively() {
        let regions = [
            EBirdSubnationalRegion(code: "US-CA-041", name: "Marin"),
            EBirdSubnationalRegion(code: "US-CA-075", name: "San Francisco"),
        ]

        let match = EBirdCandidateFormatting.matchRegion(countyName: "Marin County", in: regions)

        XCTAssertEqual(match, EBirdSubnationalRegion(code: "US-CA-041", name: "Marin"))
    }

    func testMatchRegionStripsParishAndBoroughSuffixes() {
        let regions = [
            EBirdSubnationalRegion(code: "US-LA-071", name: "Orleans"),
            EBirdSubnationalRegion(code: "US-AK-020", name: "Anchorage"),
        ]

        XCTAssertEqual(
            EBirdCandidateFormatting.matchRegion(countyName: "Orleans Parish", in: regions)?.code,
            "US-LA-071")
        XCTAssertEqual(
            EBirdCandidateFormatting.matchRegion(countyName: "Anchorage Borough", in: regions)?.code,
            "US-AK-020")
    }

    func testMatchRegionReturnsNilWhenNoNameMatches() {
        let regions = [EBirdSubnationalRegion(code: "US-CA-041", name: "Marin")]

        let match = EBirdCandidateFormatting.matchRegion(countyName: "Sonoma County", in: regions)

        XCTAssertNil(match)
    }

    func testMatchRegionReturnsNilForEmptyCountyName() {
        let regions = [EBirdSubnationalRegion(code: "US-CA-041", name: "Marin")]

        let match = EBirdCandidateFormatting.matchRegion(countyName: "   ", in: regions)

        XCTAssertNil(match)
    }

    // MARK: - buildCandidateList

    func testBuildCandidateListFormatsCommonAndScientificName() {
        let taxonomy = [
            EBirdTaxonEntry(
                speciesCode: "comrav", commonName: "Common Raven", scientificName: "Corvus corax",
                category: "species")
        ]

        let list = EBirdCandidateFormatting.buildCandidateList(
            speciesCodes: ["comrav"], taxonomy: taxonomy, limit: 10)

        XCTAssertEqual(list, "Common Raven (Corvus corax)")
    }

    func testBuildCandidateListExcludesNonSpeciesCategories() {
        let taxonomy = [
            EBirdTaxonEntry(
                speciesCode: "comrav", commonName: "Common Raven", scientificName: "Corvus corax",
                category: "species"),
            EBirdTaxonEntry(
                speciesCode: "x00776", commonName: "goose sp.", scientificName: "Anser sp.",
                category: "spuh"),
        ]

        let list = EBirdCandidateFormatting.buildCandidateList(
            speciesCodes: ["comrav", "x00776"], taxonomy: taxonomy, limit: 10)

        XCTAssertEqual(list, "Common Raven (Corvus corax)")
    }

    func testBuildCandidateListExcludesCodesNotInRegionList() {
        let taxonomy = [
            EBirdTaxonEntry(
                speciesCode: "comrav", commonName: "Common Raven", scientificName: "Corvus corax",
                category: "species"),
            EBirdTaxonEntry(
                speciesCode: "houfin", commonName: "House Finch", scientificName: "Haemorhous mexicanus",
                category: "species"),
        ]

        let list = EBirdCandidateFormatting.buildCandidateList(
            speciesCodes: ["comrav"], taxonomy: taxonomy, limit: 10)

        XCTAssertEqual(list, "Common Raven (Corvus corax)")
    }

    func testBuildCandidateListSortsAlphabeticallyByCommonName() {
        let taxonomy = [
            EBirdTaxonEntry(
                speciesCode: "houfin", commonName: "House Finch", scientificName: "Haemorhous mexicanus",
                category: "species"),
            EBirdTaxonEntry(
                speciesCode: "comrav", commonName: "Common Raven", scientificName: "Corvus corax",
                category: "species"),
        ]

        let list = EBirdCandidateFormatting.buildCandidateList(
            speciesCodes: ["houfin", "comrav"], taxonomy: taxonomy, limit: 10)

        XCTAssertEqual(list, "Common Raven (Corvus corax), House Finch (Haemorhous mexicanus)")
    }

    func testBuildCandidateListRespectsLimit() {
        let taxonomy = [
            EBirdTaxonEntry(
                speciesCode: "comrav", commonName: "Common Raven", scientificName: "Corvus corax",
                category: "species"),
            EBirdTaxonEntry(
                speciesCode: "houfin", commonName: "House Finch", scientificName: "Haemorhous mexicanus",
                category: "species"),
        ]

        let list = EBirdCandidateFormatting.buildCandidateList(
            speciesCodes: ["comrav", "houfin"], taxonomy: taxonomy, limit: 1)

        XCTAssertEqual(list, "Common Raven (Corvus corax)")
    }

    func testBuildCandidateListReturnsEmptyStringForEmptyInput() {
        let list = EBirdCandidateFormatting.buildCandidateList(
            speciesCodes: [], taxonomy: [], limit: 10)

        XCTAssertEqual(list, "")
    }

    // MARK: - buildCommonNameList

    func testBuildCommonNameListOmitsScientificNames() {
        let taxonomy = [
            EBirdTaxonEntry(
                speciesCode: "comrav", commonName: "Common Raven", scientificName: "Corvus corax",
                category: "species"),
            EBirdTaxonEntry(
                speciesCode: "houfin", commonName: "House Finch", scientificName: "Haemorhous mexicanus",
                category: "species"),
        ]

        let list = EBirdCandidateFormatting.buildCommonNameList(
            speciesCodes: ["comrav", "houfin"], taxonomy: taxonomy, limit: 10)

        XCTAssertEqual(list, "Common Raven, House Finch")
    }

    // MARK: - scientificNameByCommonName / attachScientificNames

    private static let heronTaxonomy = [
        EBirdTaxonEntry(
            speciesCode: "grbher3", commonName: "Great Blue Heron", scientificName: "Ardea herodias",
            category: "species"),
        EBirdTaxonEntry(
            speciesCode: "categr", commonName: "Great Egret", scientificName: "Ardea alba",
            category: "species"),
        EBirdTaxonEntry(
            speciesCode: "grnher", commonName: "Green Heron", scientificName: "Butorides virescens",
            category: "species"),
        EBirdTaxonEntry(
            speciesCode: "acowoo", commonName: "Acorn Woodpecker",
            scientificName: "Melanerpes formicivorus", category: "species"),
        EBirdTaxonEntry(
            speciesCode: "x00776", commonName: "heron sp.", scientificName: "Ardea sp.", category: "spuh"),
    ]

    private static var heronMap: [String: String] {
        EBirdCandidateFormatting.scientificNameByCommonName(
            speciesCodes: ["grbher3", "categr", "grnher", "acowoo", "x00776"], taxonomy: heronTaxonomy)
    }

    func testScientificNameMapKeepsEBirdCasingAndExcludesNonSpecies() {
        let map = Self.heronMap
        XCTAssertEqual(map["Great Blue Heron"], "Ardea herodias")
        XCTAssertEqual(map["Great Egret"], "Ardea alba")
        XCTAssertNil(map["heron sp."])  // "spuh" category excluded
    }

    func testAttachInsertsBinomialInDescriptionAndKeyword() {
        let result = EBirdCandidateFormatting.attachScientificNames(
            description: "A Great Blue Heron wades in the shallows.", keywords: ["heron", "water"],
            trustedKeywords: [], scientificNameByCommonName: Self.heronMap)

        XCTAssertEqual(result.description, "A Great Blue Heron (Ardea herodias) wades in the shallows.")
        XCTAssertTrue(result.keywords.contains("Ardea herodias"))
    }

    func testAttachWholeWordMatchingAvoidsWrongBinomial() {
        // The reason this exists: substring matching once turned an egret into "Branta bernicla".
        // A common name must match as a whole word, not as a fragment hiding in other text.
        let map = ["ant": "Formica sp."]  // "ant" must NOT match inside "elegant"
        let result = EBirdCandidateFormatting.attachScientificNames(
            description: "An elegant white bird stands in the marsh.", keywords: [], trustedKeywords: [],
            scientificNameByCommonName: map)

        XCTAssertEqual(result.description, "An elegant white bird stands in the marsh.")
        XCTAssertFalse(result.keywords.contains("Formica sp."))
    }

    func testAttachHandlesMultipleSpeciesFromDescriptionAndTrustedKeywords() {
        // One heron in the description, another the user named in their (trusted) keywords — both get
        // their binomial as a keyword.
        let result = EBirdCandidateFormatting.attachScientificNames(
            description: "A Great Blue Heron by the pond.", keywords: ["pond"],
            trustedKeywords: ["Green Heron"], scientificNameByCommonName: Self.heronMap)

        XCTAssertTrue(result.keywords.contains("Ardea herodias"))
        XCTAssertTrue(result.keywords.contains("Butorides virescens"))
    }

    func testAttachIgnoresModelGeneratedKeywords() {
        // The Acorn Woodpecker case: the model hallucinated a candidate species into ITS keywords for
        // an unidentified brown heron. Those must not be searched, or a hallucination gets a binomial.
        let result = EBirdCandidateFormatting.attachScientificNames(
            description: "A brown heron stands in the reeds.", keywords: ["Acorn Woodpecker", "bird"],
            trustedKeywords: [], scientificNameByCommonName: Self.heronMap)

        XCTAssertFalse(result.description.contains("Melanerpes"))
        XCTAssertFalse(result.keywords.contains("Melanerpes formicivorus"))
    }

    func testAttachMatchesPluralCommonName() {
        // "Ruddy Turnstones" (a flock) must still match the singular eBird name "Ruddy Turnstone".
        let result = EBirdCandidateFormatting.attachScientificNames(
            description: "A flock of Ruddy Turnstones on the rocks.", keywords: [], trustedKeywords: [],
            scientificNameByCommonName: ["ruddy turnstone": "Arenaria interpres"])

        XCTAssertEqual(
            result.description, "A flock of Ruddy Turnstones (Arenaria interpres) on the rocks.")
        XCTAssertTrue(result.keywords.contains("Arenaria interpres"))
    }

    func testAttachPrefersLongestCommonNameForDescriptionInsertion() {
        let map = ["heron": "Ardeidae", "great blue heron": "Ardea herodias"]
        let result = EBirdCandidateFormatting.attachScientificNames(
            description: "A Great Blue Heron.", keywords: [], trustedKeywords: [],
            scientificNameByCommonName: map)

        XCTAssertEqual(result.description, "A Great Blue Heron (Ardea herodias).")
    }

    func testAttachNoOpWhenBinomialAlreadyInDescription() {
        let original = "A Great Blue Heron (Ardea herodias) already named."
        let result = EBirdCandidateFormatting.attachScientificNames(
            description: original, keywords: [], trustedKeywords: [],
            scientificNameByCommonName: Self.heronMap)

        XCTAssertEqual(result.description, original)
    }

    func testAttachMatchesTypedSpeciesFieldNotInDescription() {
        // A guided provider (FoundationModelsProvider) hands the committed ID via the typed `species`
        // field, which may not appear in the description prose ("a large heron"). It's trusted like
        // the description, so its binomial is attached as a keyword.
        let result = EBirdCandidateFormatting.attachScientificNames(
            description: "A large heron stalks the shallows.", keywords: ["heron"], trustedKeywords: [],
            species: "Great Blue Heron", scientificNameByCommonName: Self.heronMap)

        XCTAssertTrue(result.keywords.contains("Ardea herodias"))
    }

    func testAttachEmptySpeciesChangesNothing() {
        // The text-only providers leave species empty; behavior must be identical to omitting it.
        let result = EBirdCandidateFormatting.attachScientificNames(
            description: "A Great Blue Heron by the pond.", keywords: ["pond"], trustedKeywords: [],
            species: "", scientificNameByCommonName: Self.heronMap)

        XCTAssertEqual(result.description, "A Great Blue Heron (Ardea herodias) by the pond.")
        XCTAssertTrue(result.keywords.contains("Ardea herodias"))
    }

    func testAttachNoOpWhenNoCommonNameFound() {
        let result = EBirdCandidateFormatting.attachScientificNames(
            description: "A wooden bridge over a river.", keywords: ["bridge"], trustedKeywords: [],
            scientificNameByCommonName: Self.heronMap)

        XCTAssertEqual(result.description, "A wooden bridge over a river.")
        XCTAssertEqual(result.keywords, ["bridge"])
    }

    func testRegionalScientificNameAcceptsRegionalSpecies() {
        // A guided provider's guess that IS a real species in the region validates, returning its
        // binomial — case-insensitively on the exact common name.
        XCTAssertEqual(
            EBirdCandidateFormatting.regionalScientificName(
                forSpecies: "great blue heron", scientificNameByCommonName: Self.heronMap),
            "Ardea herodias")
    }

    func testRegionalScientificNameRejectsNonRegionalSpecies() {
        // The failure the post-hoc validation exists to catch: FoundationModelsProvider names a species
        // ("American Goldeneye") absent from the region list, so it must not validate.
        XCTAssertNil(
            EBirdCandidateFormatting.regionalScientificName(
                forSpecies: "American Goldeneye", scientificNameByCommonName: Self.heronMap))
    }

    func testRegionalScientificNameRejectsPartialCommonName() {
        // Stricter than attachScientificNames' whole-word search: a partial name is not an exact match,
        // so it does not validate — a false accept here would promote a hallucinated ID into metadata.
        XCTAssertNil(
            EBirdCandidateFormatting.regionalScientificName(
                forSpecies: "Blue Heron", scientificNameByCommonName: Self.heronMap))
    }

    func testRegionalScientificNameEmptySpeciesIsNil() {
        XCTAssertNil(
            EBirdCandidateFormatting.regionalScientificName(
                forSpecies: "   ", scientificNameByCommonName: Self.heronMap))
    }

    // MARK: - resolveSplitSpecies

    private static let marinShorebirds = [
        "Prairie Willet": "Tringa inornata",
        "Greater Yellowlegs": "Tringa melanoleuca",
        "Lesser Yellowlegs": "Tringa flavipes",
    ]

    func testResolveSplitSpeciesRenamesLumpedWilletToPrairieWillet() {
        let resolved = EBirdCandidateFormatting.resolveSplitSpecies(
            description: "A Willet (Tringa semipalmata) in non-breeding plumage stands on one leg.",
            keywords: ["Willet", "Tringa semipalmata", "shorebird"],
            scientificNameByCommonName: Self.marinShorebirds)

        XCTAssertEqual(
            resolved.description,
            "A Prairie Willet (Tringa inornata) in non-breeding plumage stands on one leg.")
        XCTAssertEqual(resolved.keywords, ["Prairie Willet", "Tringa inornata", "shorebird"])
    }

    func testResolveSplitSpeciesLeavesAmbiguousNameAlone() {
        let resolved = EBirdCandidateFormatting.resolveSplitSpecies(
            description: "A Yellowlegs (Tringa totanus) wades.", keywords: [],
            scientificNameByCommonName: Self.marinShorebirds)

        XCTAssertEqual(resolved.description, "A Yellowlegs (Tringa totanus) wades.")
    }

    func testResolveSplitSpeciesLeavesRegionalNameAlone() {
        let resolved = EBirdCandidateFormatting.resolveSplitSpecies(
            description: "A Greater Yellowlegs (Tringa totanus) wades.", keywords: [],
            scientificNameByCommonName: Self.marinShorebirds)

        XCTAssertEqual(resolved.description, "A Greater Yellowlegs (Tringa totanus) wades.")
    }

    func testResolveSplitSpeciesLeavesRegionalBinomialAlone() {
        let resolved = EBirdCandidateFormatting.resolveSplitSpecies(
            description: "A Willet (Tringa inornata) wades.", keywords: [],
            scientificNameByCommonName: Self.marinShorebirds)

        XCTAssertEqual(resolved.description, "A Willet (Tringa inornata) wades.")
    }

    func testResolveSplitSpeciesNeedsABinomial() {
        let resolved = EBirdCandidateFormatting.resolveSplitSpecies(
            description: "A Willet wades.", keywords: ["Willet"],
            scientificNameByCommonName: Self.marinShorebirds)

        XCTAssertEqual(resolved.description, "A Willet wades.")
        XCTAssertEqual(resolved.keywords, ["Willet"])
    }
}
