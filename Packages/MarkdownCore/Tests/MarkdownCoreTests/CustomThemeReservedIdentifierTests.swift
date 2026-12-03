@testable import MarkdownCore
import XCTest

final class CustomThemeReservedIdentifierTests: XCTestCase {
    func testBuiltInASCIIFrostIdentifierIsReserved() {
        let data = Data(#"{"schemaVersion":1,"id":"builtin-ascii-frost","name":"ASCII Frost","light":{}}"#.utf8)

        XCTAssertEqual(
            CustomThemeValidation.validate(data),
            .failure(.reservedIdentifier("builtin-ascii-frost"))
        )
    }

    func testUnprefixedASCIIFrostStillBelongsToImportedThemes() {
        let data = Data(#"{"schemaVersion":1,"id":"ascii-frost","name":"My Frost","light":{}}"#.utf8)

        XCTAssertEqual(
            CustomThemeValidation.validate(data),
            .success(CustomThemeDocument(id: "ascii-frost", name: "My Frost", light: .init()))
        )
    }
}
