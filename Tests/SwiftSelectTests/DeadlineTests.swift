import XCTest

@testable import SwiftSelectCore

final class DeadlineTests: XCTestCase {
    func testReturnsTheValueWhenTheOperationFinishesInTime() async {
        let value = await Deadline.value(within: 2) { 42.0 }

        XCTAssertEqual(value, 42.0)
    }

    func testReturnsNilPromptlyWhenTheOperationRunsOver() async {
        let start = ContinuousClock.now

        let value = await Deadline.value(within: 0.2) { () async -> Double? in
            try? await Task.sleep(for: .seconds(10))
            return 1
        }

        XCTAssertNil(value)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(2))
    }
}
