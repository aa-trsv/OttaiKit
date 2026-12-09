@testable import OttaiKit
import XCTest

final class OttaiDiagnosticLogTests: XCTestCase {
    func testOsLogSpecifiersAreFilledInOrder() {
        let text = OttaiDiagnosticLog.render(
            "name %{public}@, rssi=%{public}d, ratio %.1f, id %02x",
            ["Ottai", -61, 2.5, 7]
        )
        XCTAssertEqual(text, "name Ottai, rssi=-61, ratio 2.5, id 7")
    }

    func testSpecifierAndArgumentTypeMismatchDoesNotCrash() {
        // os_log tolerates this; String(format:) would crash on %@ with an integer.
        XCTAssertEqual(OttaiDiagnosticLog.render("waited %{public}d s for %{public}@", [5.0, 3]), "waited 5.0 s for 3")
    }

    func testMissingArgumentsAndLiteralPercent() {
        XCTAssertEqual(OttaiDiagnosticLog.render("100%% of %{public}@ and %{public}@", ["a"]), "100% of a and ?")
        XCTAssertEqual(OttaiDiagnosticLog.render("trailing %", []), "trailing %")
    }

    func testBufferKeepsOnlyTheNewestLines() {
        OttaiDiagnosticLog.clear()
        for index in 0 ..< 520 {
            OttaiDiagnosticLog.record(category: "Test", format: "line %{public}d", args: [index])
        }
        let lines = OttaiDiagnosticLog.snapshot()
        XCTAssertEqual(lines.count, 500)
        XCTAssertTrue(lines.first?.hasSuffix("[Test] line 20") ?? false)
        XCTAssertTrue(lines.last?.hasSuffix("[Test] line 519") ?? false)
        OttaiDiagnosticLog.clear()
    }
}
