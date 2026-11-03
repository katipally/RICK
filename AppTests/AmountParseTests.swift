@testable import Rick
import XCTest

final class AmountParseTests: XCTestCase {
    func testReadsBothDecimalMarksAndGrouping() {
        let cases: [(String, Decimal?)] = [("12.5", 12.5), ("12,5", 12.5), ("1,234.50", 1234.5), ("1.234,50", 1234.5), ("1,234,567", 1_234_567), (".5", 0.5), ("1 000", 1000), ("12.", 12), ("abc", nil), ("", nil), (",", nil)]
        for (text, expected) in cases { XCTAssertEqual(InputPart.parse(text), expected, text) }
    }
}
