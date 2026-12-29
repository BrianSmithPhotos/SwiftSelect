import XCTest

@testable import SwiftSelect
@testable import SwiftSelectCore

final class ProcessMoveScopeTests: XCTestCase {
    private func makeAsset(_ name: String) -> PhotoAsset {
        PhotoAsset(id: URL(fileURLWithPath: "/card/\(name)"))
    }

    func testSingleAssetScopeResolvesToJustThatAsset() {
        let asset = makeAsset("P1010042.JPG")

        XCTAssertEqual(ProcessMoveScope.singleAsset(asset).assets, [asset])
    }

    func testCaptureSetScopeResolvesToAllMembers() {
        let members = [makeAsset("P1010042.JPG"), makeAsset("P1010042.ORF")]
        let captureSet = CaptureSet(members: members)

        XCTAssertEqual(ProcessMoveScope.captureSet(captureSet).assets, members)
    }

    func testSessionScopeResolvesToAllMembersOfEveryCaptureSetInOrder() {
        let firstSet = CaptureSet(members: [makeAsset("P1010042.JPG")])
        let secondSet = CaptureSet(members: [makeAsset("P1010099.JPG"), makeAsset("P1010099.ORF")])

        let assets = ProcessMoveScope.session([firstSet, secondSet]).assets

        XCTAssertEqual(assets, firstSet.members + secondSet.members)
    }

    func testSessionScopeLeavesOutProcessedFilesButKeepsTheRestOfTheirSet() {
        let done = CaptureSet(members: [makeAsset("P1010042.JPG"), makeAsset("P1010042.RW2")])
        let partlyDone = CaptureSet(members: [makeAsset("P1010099.JPG"), makeAsset("P1010099.RW2")])

        let assets = ProcessMoveScope.session(
            [done, partlyDone],
            excludingPaths: ["/card/P1010042.JPG", "/card/P1010042.RW2", "/card/P1010099.JPG"]
        ).assets

        XCTAssertEqual(assets, [makeAsset("P1010099.RW2")])
    }
}
