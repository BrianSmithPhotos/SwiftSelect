import XCTest

@testable import SwiftSelect
@testable import SwiftSelectCore

final class MetadataEditParsingTests: XCTestCase {
    // MARK: - parseKeywords

    func testParseKeywordsSplitsAndTrimsCommaSeparatedList() {
        let keywords = MetadataEditParsing.parseKeywords(" sunset , beach,  ocean ")

        XCTAssertEqual(keywords, ["sunset", "beach", "ocean"])
    }

    func testParseKeywordsDropsEmptyEntries() {
        let keywords = MetadataEditParsing.parseKeywords("sunset,,  ,beach")

        XCTAssertEqual(keywords, ["sunset", "beach"])
    }

    func testParseKeywordsEmptyStringReturnsEmptyArray() {
        XCTAssertEqual(MetadataEditParsing.parseKeywords(""), [])
    }

    // MARK: - userAddedKeywords / merging

    func testUserAddedKeywordsReturnsOnlyWhatIsNotLoadedFromTheFile() {
        let added = MetadataEditParsing.userAddedKeywords(
            current: ["egret", "marsh", "great blue heron"], loaded: ["egret", "marsh"])

        XCTAssertEqual(added, ["great blue heron"])
    }

    func testUserAddedKeywordsMatchesLoadedKeywordsCaseInsensitively() {
        let added = MetadataEditParsing.userAddedKeywords(
            current: ["Egret", "great blue heron"], loaded: ["egret"])

        XCTAssertEqual(added, ["great blue heron"])
    }

    func testUserAddedKeywordsUnchangedBufferAddsNothing() {
        XCTAssertEqual(
            MetadataEditParsing.userAddedKeywords(current: ["egret", "marsh"], loaded: ["egret", "marsh"]), [])
    }

    func testMergingPutsUserKeywordsFirst() {
        let merged = MetadataEditParsing.merging(
            userAdded: ["great blue heron"], into: ["heron", "wading bird", "wetland"])

        XCTAssertEqual(merged, ["great blue heron", "heron", "wading bird", "wetland"])
    }

    func testMergingDoesNotDuplicateAKeywordTheModelAlreadyReturned() {
        let merged = MetadataEditParsing.merging(
            userAdded: ["great blue heron"], into: ["Great Blue Heron", "wetland"])

        XCTAssertEqual(merged, ["Great Blue Heron", "wetland"])
    }

    func testMergingNothingAddedLeavesTheModelListAlone() {
        XCTAssertEqual(MetadataEditParsing.merging(userAdded: [], into: ["heron", "wetland"]), ["heron", "wetland"])
    }

    // MARK: - parseGPS

    func testParseGPSValidLatitudeAndLongitudeReusesGivenAltitude() {
        let gps = MetadataEditParsing.parseGPS(latitudeText: "12.3456", longitudeText: "-98.7654", altitude: 42.0)

        XCTAssertEqual(gps, GPSCoordinate(latitude: 12.3456, longitude: -98.7654, altitude: 42.0))
    }

    func testParseGPSBlankLatitudeReturnsNil() {
        let gps = MetadataEditParsing.parseGPS(latitudeText: "  ", longitudeText: "-98.7654", altitude: nil)

        XCTAssertNil(gps)
    }

    func testParseGPSBlankLongitudeReturnsNil() {
        let gps = MetadataEditParsing.parseGPS(latitudeText: "12.3456", longitudeText: "", altitude: nil)

        XCTAssertNil(gps)
    }

    func testParseGPSUnparseableTextReturnsNil() {
        let gps = MetadataEditParsing.parseGPS(latitudeText: "north", longitudeText: "-98.7654", altitude: nil)

        XCTAssertNil(gps)
    }

    // MARK: - coordinatePair

    func testCoordinatePairSplitsGoogleMapsCopy() {
        let pair = MetadataEditParsing.coordinatePair("37.973444, -122.481740")

        XCTAssertEqual(pair?.latitude, 37.973444)
        XCTAssertEqual(pair?.longitude, -122.481740)
    }

    func testCoordinatePairToleratesSurroundingWhitespace() {
        let pair = MetadataEditParsing.coordinatePair("  -33.8568,151.2153 \n")

        XCTAssertEqual(pair?.latitude, -33.8568)
        XCTAssertEqual(pair?.longitude, 151.2153)
    }

    /// The exact clipboard bytes from a Google Maps copy (2026-12-10): two newlines and an icon
    /// glyph (private-use U+E52E) trail the coordinates.
    func testCoordinatePairIgnoresGoogleMapsTrailingIconGlyph() {
        let pair = MetadataEditParsing.coordinatePair("37.973444, -122.481740\n\n\u{E52E}\n")

        XCTAssertEqual(pair?.latitude, 37.973444)
        XCTAssertEqual(pair?.longitude, -122.481740)
    }

    /// The same copy if a single-line field turns the newlines into spaces.
    func testCoordinatePairIgnoresIconGlyphOnTheSameLine() {
        let pair = MetadataEditParsing.coordinatePair("37.973444, -122.481740  \u{E52E} ")

        XCTAssertEqual(pair?.longitude, -122.481740)
    }

    /// The exact clipboard text from an Apple Maps copy (2026-12-10): degree signs and
    /// hemisphere letters instead of signs.
    func testCoordinatePairReadsAppleMapsHemispheres() {
        let pair = MetadataEditParsing.coordinatePair("37.97142\u{00B0} N, 122.48064\u{00B0} W")

        XCTAssertEqual(pair?.latitude, 37.97142)
        XCTAssertEqual(pair?.longitude, -122.48064)
    }

    func testCoordinatePairSouthAndEastHemispheres() {
        let pair = MetadataEditParsing.coordinatePair("33.8568\u{00B0} S, 151.2153\u{00B0} E")

        XCTAssertEqual(pair?.latitude, -33.8568)
        XCTAssertEqual(pair?.longitude, 151.2153)
    }

    func testCoordinatePairRejectsSwappedHemispheres() {
        XCTAssertNil(MetadataEditParsing.coordinatePair("122.48064\u{00B0} W, 37.97142\u{00B0} N"))
    }

    func testCoordinatePairSingleNumberReturnsNil() {
        XCTAssertNil(MetadataEditParsing.coordinatePair("37.973444"))
    }

    func testCoordinatePairNonNumericReturnsNil() {
        XCTAssertNil(MetadataEditParsing.coordinatePair("San Rafael, CA"))
    }

    func testCoordinatePairThreeNumbersReturnsNil() {
        XCTAssertNil(MetadataEditParsing.coordinatePair("1, 2, 3"))
    }

    // MARK: - gpsTextIsUnreadable

    func testGPSTextBothBlankIsNotUnreadable() {
        XCTAssertFalse(MetadataEditParsing.gpsTextIsUnreadable(latitudeText: " ", longitudeText: ""))
    }

    func testGPSTextValidPairIsNotUnreadable() {
        XCTAssertFalse(MetadataEditParsing.gpsTextIsUnreadable(latitudeText: "37.9", longitudeText: "-122.4"))
    }

    func testGPSTextPastedPairLeftInLatitudeIsUnreadable() {
        XCTAssertTrue(
            MetadataEditParsing.gpsTextIsUnreadable(latitudeText: "37.9, -122.4", longitudeText: ""))
    }

    func testGPSTextOneFieldMissingIsUnreadable() {
        XCTAssertTrue(MetadataEditParsing.gpsTextIsUnreadable(latitudeText: "37.9", longitudeText: ""))
    }
}
