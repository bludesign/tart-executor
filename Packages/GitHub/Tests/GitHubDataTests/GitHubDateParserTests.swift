import Foundation
@testable import GitHubData
import XCTest

final class GitHubDateParserTests: XCTestCase {
    func testWholeAndFractionalSecondsWithTimeZoneOffsets() throws {
        let midnight = try XCTUnwrap(GitHubDateParser.date(from: "2026-12-12T00:00:00Z"))
        let offset = try XCTUnwrap(GitHubDateParser.date(from: "2026-12-11T19:00:00.123456-05:00"))
        XCTAssertEqual(offset.timeIntervalSince(midnight), 0.123456, accuracy: 0.000001)
    }

    func testMissingAndInvalidTimestampsReturnNil() {
        XCTAssertNil(GitHubDateParser.date(from: nil))
        XCTAssertNil(GitHubDateParser.date(from: ""))
        XCTAssertNil(GitHubDateParser.date(from: "invalid"))
        XCTAssertNil(GitHubDateParser.date(from: "2026-12-12T00:00:00"))
    }
}
