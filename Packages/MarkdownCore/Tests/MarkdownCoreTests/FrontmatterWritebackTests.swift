@testable import MarkdownCore
import XCTest

/// Inspector writeback must leave valid YAML that reads back as the edited value, and the
/// inspector must see the same frontmatter fences as the preview and the editor.
final class FrontmatterWritebackTests: XCTestCase {
    func testQuotedKeyEditReplacesTheEntryInsteadOfAddingADuplicate() throws {
        for keyToken in ["\"title\"", "'title'"] {
            let text = "---\n\(keyToken): Old\ndraft: true\n---\nBody\n"
            XCTAssertEqual(try XCTUnwrap(Frontmatter.parse(text).block).fields.map(\.key), ["title", "draft"])

            let updated = try XCTUnwrap(Frontmatter.updating(text, key: "title", value: .string("New")))

            XCTAssertEqual(updated, "---\n\(keyToken): \"New\"\ndraft: true\n---\nBody\n")
            let reparsed = Frontmatter.parse(updated)
            XCTAssertNil(reparsed.error)
            XCTAssertEqual(reparsed.block?.fieldValues["title"], .string("New"))
        }
    }

    func testQuotedKeyMayContainAColon() throws {
        let text = "---\n\"a: b\": one\n---\n"
        let block = try XCTUnwrap(Frontmatter.parse(text).block)
        XCTAssertEqual(block.fields.map(\.key), ["a: b"])
        XCTAssertEqual(block.fields.first?.rawValue, "one")

        let updated = try XCTUnwrap(Frontmatter.updating(text, key: "a: b", value: .string("two")))
        XCTAssertEqual(updated, "---\n\"a: b\": \"two\"\n---\n")
    }

    func testPlainKeyEndsAtTheColonFollowedBySpace() throws {
        let text = "---\nurl: https://example.com/a:b\na:b: c\n---\n"
        let block = try XCTUnwrap(Frontmatter.parse(text).block)
        XCTAssertEqual(block.fields.map(\.key), ["url", "a:b"])
        XCTAssertEqual(block.fieldValues["url"], .string("https://example.com/a:b"))
        XCTAssertEqual(block.fields.last?.rawValue, "c")
    }

    func testAppendedKeyIsQuotedWhenItIsNotAPlainIdentifier() {
        let text = "---\ntitle: Post\n---\n"
        XCTAssertEqual(
            Frontmatter.updating(text, key: "og:image", value: .string("a.png")),
            "---\ntitle: Post\n\"og:image\": \"a.png\"\n---\n"
        )
        XCTAssertEqual(
            Frontmatter.updating(text, key: "slug", value: .string("post")),
            "---\ntitle: Post\nslug: \"post\"\n---\n"
        )
    }

    func testDateTextThatIsNotAPlainScalarIsWrittenQuoted() throws {
        let text = "---\ntitle: Post\ndate: June 16\n---\nBody\n"
        for typed in [
            "{draft: true}",
            "[2026]",
            "a: b",
            "# note",
            "x # note",
            "*alias",
            "&anchor x",
            "!!int 3",
            " padded",
            "two\nlines",
        ] {
            let updated = try XCTUnwrap(
                Frontmatter.updating(text, key: "date", value: .date(typed)),
                typed.debugDescription
            )
            let mapping = try Frontmatter.ParsedMapping(yaml: XCTUnwrap(Frontmatter.parse(updated).block).rawYAML)
                .values
            XCTAssertEqual(mapping["date"] as? String, typed, typed.debugDescription)
            XCTAssertEqual(Set(mapping.keys), ["title", "date"], typed.debugDescription)
        }
    }

    func testPlainDatesStayPlainAndQuotedDatesStayQuoted() {
        let plain = "---\ndate: 2026-01-01\n---\n"
        XCTAssertEqual(
            Frontmatter.updating(plain, key: "date", value: .date("2026-06-17")),
            "---\ndate: 2026-06-17\n---\n"
        )
        XCTAssertEqual(
            Frontmatter.updating(plain, key: "date", value: .date("June 17, 2026")),
            "---\ndate: June 17, 2026\n---\n"
        )

        let quoted = "---\ndate: \"2026-01-01\"\n---\n"
        XCTAssertEqual(
            Frontmatter.updating(quoted, key: "date", value: .date("2026-06-17")),
            "---\ndate: \"2026-06-17\"\n---\n"
        )
    }

    func testEditThatWouldNotReadBackIsRefused() {
        // An explicit `? key` entry is not a line the rewrite recognizes, so it would append
        // a second `title`. The re-parse sees the duplicate and the edit is refused.
        let explicitKey = "---\n? title\n: Old\n---\nBody\n"
        XCTAssertNil(Frontmatter.parse(explicitKey).error)
        XCTAssertNil(Frontmatter.updating(explicitKey, key: "title", value: .string("New")))
    }

    func testTOMLFrontmatterIsRecognizedAndReadOnly() throws {
        let text = "+++\ntitle = \"Post\"\n+++\nBody\n"
        let result = Frontmatter.parse(text)
        let block = try XCTUnwrap(result.block)

        XCTAssertTrue(result.hasFrontmatter)
        XCTAssertEqual(block.format, .toml)
        XCTAssertEqual(block.rawYAML, "title = \"Post\"\n")
        XCTAssertTrue(block.fields.isEmpty)
        XCTAssertNotNil(result.error)
        XCTAssertNil(Frontmatter.updating(text, key: "title", value: .string("New")))
        XCTAssertEqual(Frontmatter.parse("+++\r\ntitle = 1\r\n+++ \r\n").block?.format, .toml)
    }

    func testUnclosedOrLongerPlusRunIsNotFrontmatter() {
        XCTAssertFalse(Frontmatter.parse("+++\ntitle = \"Post\"\n").hasFrontmatter)
        XCTAssertFalse(Frontmatter.parse("++++\ntitle = 1\n++++\n").hasFrontmatter)
        XCTAssertFalse(Frontmatter.parse("+++x\ntitle = 1\n+++\n").hasFrontmatter)
    }

    func testFenceLinesMayEndWithSpacesOrTabs() {
        let text = "--- \ntitle: Old\n---\t\nBody\n"
        let result = Frontmatter.parse(text)
        XCTAssertNil(result.error)
        XCTAssertEqual(result.block?.fieldValues["title"], .string("Old"))
        XCTAssertEqual(
            Frontmatter.updating(text, key: "title", value: .string("New")),
            "---\ntitle: \"New\"\n---\nBody\n"
        )
        XCTAssertFalse(Frontmatter.parse("----\ntitle: Old\n----\n").hasFrontmatter)
        XCTAssertFalse(Frontmatter.parse("--- x\ntitle: Old\n---\n").hasFrontmatter)
        XCTAssertEqual(
            Frontmatter.parse("---\ntitle: Old\n--- x\n").error?.message,
            "Missing closing frontmatter delimiter."
        )
    }

    /// The line-based reader does not know every spelling of a key. Such a line still ends the
    /// value above it.
    func testAKeyInAnUnknownSpellingEndsTheValueAboveIt() throws {
        for line in ["? other", "!!str other: 1", "&anchor other: 1"] {
            let text = "---\ncount: 3\ndraft: false\n\(line)\n---\n"
            let fields = try XCTUnwrap(Frontmatter.parse(text).block?.fields)
            XCTAssertEqual(fields.first { $0.key == "draft" }?.rawValue, "false", line)
            XCTAssertEqual(
                Frontmatter.updating(text, key: "draft", value: .bool(true)),
                "---\ncount: 3\ndraft: true\n\(line)\n---\n"
            )
        }
    }

    func testBlankLinesBeforeAnIndentedCommentSurviveAnEdit() throws {
        for (value, edited) in [
            ("x", "\"y\""), ("x # why", "\"y\" # why"), ("|\n    x", "\"y\""), ("\n  - |\n    x", "\"y\""),
        ] {
            let rest = "\n\n  # about tags\n\n  # more\ntags: []\n---\n"
            let text = "---\ntitle: \(value)\(rest)"
            XCTAssertEqual(
                Frontmatter.updating(text, key: "title", value: .string("y")), "---\ntitle: \(edited)\(rest)"
            )
            let title = try XCTUnwrap(Frontmatter.parse(text).block?.fields.first { $0.key == "title" })
            XCTAssertEqual(title.rawValue?.contains("about tags"), false)
        }
    }

    /// In a block scalar such a line is text, so it goes with the value.
    func testAnIndentedHashLineOfABlockScalarIsReplacedWithIt() {
        for header in ["|", ">-", "|2"] {
            let first = header == "|2" ? "    one" : "  one"
            XCTAssertEqual(
                Frontmatter.updating(
                    "---\ntitle: \(header)\n\(first)\n\n  # two\ntags: []\n---\n", key: "title", value: .string("y")
                ),
                "---\ntitle: \"y\"\ntags: []\n---\n"
            )
        }
    }

    /// A quoted string over several lines is text up to its closing quote, and a tag or an anchor does
    /// not change what a block scalar holds. What follows the value is still a comment.
    func testAHashLineInsideAQuotedOrTaggedValueIsReplacedWithIt() throws {
        for value in [
            "\"first\n  # second\"", "'a\n  #b\n\n  #c'", "\"a\n# b\"", "[\"a\n  # b\"]", "\n  - 'a\n    # b'",
            "&a |2\n    one\n  # two", "!!str >2-\n    one\n  # two", "\n  - |\n    one\n    # two",
        ] {
            for rest in ["\ntags: []\n---\n", "\n\n # about tags\ntags: []\n---\n"] {
                let text = "---\ntitle: \(value)\(rest)"
                XCTAssertEqual(
                    Frontmatter.updating(text, key: "title", value: .string("y")), "---\ntitle: \"y\"\(rest)", value
                )
                let title = try XCTUnwrap(Frontmatter.parse(text).block?.fields.first { $0.key == "title" })
                XCTAssertEqual(title.rawValue?.contains("about tags"), false, value)
            }
        }
    }

    func testTheLineThatEndsTheYAMLDocumentIsNotPartOfTheLastValue() {
        for (value, end) in [("x", "..."), ("|\n  x\n  ...", "... # end"), ("x", "...\n\n# Heading\n")] {
            XCTAssertEqual(
                Frontmatter.updating("---\ntitle: \(value)\n\(end)\n---\nbody\n", key: "title", value: .string("y")),
                "---\ntitle: \"y\"\n\(end)\n---\nbody\n"
            )
        }
    }

    /// The inspector shows these values and does not edit them.
    func testAReadOnlyValueIsShownWithoutItsCommentOrAnchor() throws {
        let block = try XCTUnwrap(Frontmatter.parse("---\ncount: 3 # todo\nbase: &x 1\ncopy: *x\n---\n").block)
        XCTAssertEqual(block.fields.map(\.value), [.raw("3"), .raw("1"), .raw("1")])
    }

    func testZeroIndentedSequenceBlockScalarBlankLinesQuotedDraftAndExportTitle() throws {
        // BUG-04: zero-indented YAML sequence must be replaced completely.
        let seq = "---\ntags:\n- swift\n- macos\ndraft: false\n---\nBody\n"
        let seqUpdated = try XCTUnwrap(Frontmatter.updating(seq, key: "tags", value: .stringList(["ios"])))
        XCTAssertEqual(seqUpdated, "---\ntags:\n  - \"ios\"\ndraft: false\n---\nBody\n")

        // BUG-04: multiline block scalar containing an internal blank line must be replaced completely.
        let blockScalar = "---\ndescription: |\n  para 1\n\n  para 2\ndraft: false\n---\nBody\n"
        let scalarUpdated = try XCTUnwrap(Frontmatter.updating(
            blockScalar,
            key: "description",
            value: .string("short")
        ))
        XCTAssertEqual(scalarUpdated, "---\ndescription: \"short\"\ndraft: false\n---\nBody\n")

        // BUG-04: quoted draft string stays .string, not coerced to .bool.
        let quotedDraft = "---\ndraft: \"true\"\n---\nBody\n"
        XCTAssertEqual(Frontmatter.parse(quotedDraft).block?.fieldValues["draft"], .string("true"))

        // Additive Frontmatter.exportTitle(from:) primitive.
        XCTAssertEqual(Frontmatter.exportTitle(from: "---\ntitle: Hello World\n---\nBody"), "Hello World")
        XCTAssertNil(Frontmatter.exportTitle(from: "---\ntitle: \"   \"\n---\nBody"))
        XCTAssertNil(Frontmatter.exportTitle(from: "# No frontmatter"))
    }
}
