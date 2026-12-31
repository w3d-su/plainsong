#if os(macOS)
    import AppKit
    import MarkdownCore
    @testable import PreviewKit
    import WebKit
    import XCTest

    @MainActor
    final class PreviewDetachedCompositionTests: XCTestCase {
        func testNestedSelectionDuringSuffixShift() async throws {
            let prose = (1 ... 12).map { "Filler \($0): " + String(repeating: "plain words ", count: 30) }
                .joined(separator: "\n\n")
            try await verifyNestedSelection(filler: "\(prose)\n\n", expectedLines: "27,28,29,30")
        }

        func testNestedSelectionDuringWholeRender() async throws {
            try await verifyNestedSelection(filler: "", expectedLines: "3,4,5,6")
        }

        private func verifyNestedSelection(filler: String, expectedLines: String) async throws {
            let suffix = "\n\n\(filler)- parent\n  - same\n- other\n- same\n"
            let fixture = try await PreviewTextEditHostedFixture.make(source: "a\nb\nc" + suffix)
            defer { fixture.close() }
            let apply = fixture.controller.onTextEdited
            fixture.controller.onTextEdited = { edit, session in
                guard edit.expected == "\nb\n", edit.range == NSRange(location: 1, length: 3) else { return false }
                session.replaceText((session.text as NSString).replacingCharacters(
                    in: edit.range,
                    with: edit.replacement
                ))
                return true
            }
            try await fixture.pressBlock("p", caretInLastTextNodeAt: 4)
            let selected = try await fixture.string("""
            (() => {
              const first = document.querySelector("#preview-root p").firstChild;
              getSelection().setBaseAndExtent(first, 1, first, 4);
              return getSelection().getRangeAt(0).toString();
            })()
            """)
            XCTAssertEqual(selected, "\nb\n")
            fixture.insert("X")
            let shifted = "aXc" + suffix
            try await fixture.waitForSource(shifted)
            fixture.controller.onTextEdited = apply
            try await markAcrossItems(in: fixture)
            fixture.renderSession()
            try await fixture.waitForRenderOfCurrentSource()
            let marked = try await fixture
                .string("document.querySelector('#preview-root li[contenteditable]')?.textContent ?? ''")
            XCTAssertTrue(marked.contains("ㄊ"))
            fixture.insert("臺")
            try await fixture.wait("composition restored") {
                try await fixture.string("document.querySelector('#preview-root li li')?.textContent ?? ''") == "same"
            }
            let lines = try await fixture.string("""
            Array.from(document.querySelectorAll('#preview-root li'), el => el.dataset.line).join(',')
            """)
            XCTAssertEqual(lines, expectedLines)
            try await fixture.pressBlock("li li", caretInLastTextNodeAt: 4)
            fixture.insert("Z")
            try await fixture.wait("following edit") { fixture.session.text.contains("Z") }
            try await fixture.waitForRenderOfCurrentSource()
            let expected = shifted.replacingOccurrences(of: "  - same", with: "  - sameZ")
            XCTAssertTrue(fixture.session.text == expected, String(fixture.session.text.suffix(40)))
            XCTAssertEqual(fixture.refused, 0)
        }

        private func markAcrossItems(in fixture: PreviewTextEditHostedFixture) async throws {
            let nested = try await fixture.string("""
            (() => {
              const parent = document.querySelector("#preview-root li");
              parent.dispatchEvent(new MouseEvent("mousedown", { bubbles: true, cancelable: true, button: 0 }));
              parent.focus();
              getSelection().setBaseAndExtent(parent.firstChild, 5, parent, parent.childNodes.length);
              return getSelection().toString();
            })()
            """)
            XCTAssertTrue(nested.contains("same"))
            fixture.input.setMarkedText("ㄊ", selectedRange: NSRange(location: 1, length: 0),
                                        replacementRange: NSRange(location: NSNotFound, length: 0))
            try await fixture.wait("marked text replaces the selection") {
                try await fixture.string("document.querySelector('#preview-root li').textContent").contains("ㄊ")
            }
            let nestedItem = try await fixture
                .string("document.querySelector('#preview-root li ul li')?.outerHTML ?? ''")
            XCTAssertEqual(nestedItem, "")
        }
    }
#endif
