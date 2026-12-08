import XCTest
@testable import UniversalTrailVector

final class FormatTests: XCTestCase {
    func testFourCC() {
        XCTAssertEqual(SectionType.name(SectionType.geometry), "GEOM")
        XCTAssertEqual(TVRFormat.magic.count, 8)
    }
}
