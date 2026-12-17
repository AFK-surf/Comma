import XCTest
@testable import Comma

/// The vectors every client shares (TypeScript, Pion and Android hold the same list).
final class DisplayCreditsTests: XCTestCase {
    func testRawMicroCreditsReadAsDisplayCredits() {
        let vectors: [(Int64, String)] = [
            (0, "0"), (1, "<1"), (420, "<1"), (999, "<1"), (1_000, "1"), (1_999, "1"), (59_636_846, "59,636"),
            (2_000_000, "2,000"), (5_000_000, "5,000"), (20_000_000, "20,000"), (80_000_000, "80,000"),
            (1_234_567_890, "1,234,567"),
        ]
        let english = Locale(identifier: "en_US")
        for (raw, shown) in vectors {
            XCTAssertEqual(formatDisplayCredits(raw, locale: english), shown, "\(raw)")
        }
        XCTAssertEqual(formatDisplayCredits(-5_000, locale: english), "0")
        // A locale that leaves four digits ungrouped by default still groups them.
        XCTAssertEqual(formatDisplayCredits(2_000_000, locale: Locale(identifier: "es_ES")), "2.000")
    }
}
