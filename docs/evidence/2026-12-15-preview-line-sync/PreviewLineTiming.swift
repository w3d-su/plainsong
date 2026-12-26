#if os(macOS)
    import Foundation
    @testable import PreviewKit
    import XCTest

    @MainActor
    final class PreviewLineTiming: XCTestCase {
        func testNestedTyping() async throws {
            var source = "- parent\n  - same\n- same\n"
            let fixture = try await PreviewTextEditHostedFixture.make(source: source)
            defer { fixture.close() }
            let focused = try await fixture.string("""
            (() => {
              const parent = document.querySelector("#preview-root li");
              parent.dispatchEvent(new MouseEvent("mousedown", { bubbles: true, cancelable: true, button: 0 }));
              parent.focus();
              getSelection().collapse(parent.firstChild, 6);
              return parent.getAttribute("contenteditable");
            })()
            """)
            XCTAssertEqual(focused, "plaintext-only")
            let apply = try XCTUnwrap(fixture.controller.onTextEdited)
            var accepted: UInt64?
            var completed: UInt64?
            fixture.controller.onTextEdited = { edit, session in
                guard apply(edit, session) else { return false }
                accepted = DispatchTime.now().uptimeNanoseconds
                return true
            }
            fixture.controller.renderCompletionObserver = { _ in
                completed = DispatchTime.now().uptimeNanoseconds
            }
            for index in 0 ..< 36 {
                let character = index.isMultiple(of: 2) ? "x" : "臺"
                let endOfParent = try XCTUnwrap(source.firstIndex(of: "\n"))
                source.insert(contentsOf: character, at: endOfParent)
                accepted = nil
                completed = nil
                let started = DispatchTime.now().uptimeNanoseconds
                fixture.insert(character)
                try await fixture.waitForSource(source)
                try await fixture.waitForRenderOfCurrentSource()
                let applied = try XCTUnwrap(accepted)
                let rendered = try XCTUnwrap(completed)
                XCTAssertGreaterThanOrEqual(rendered, applied)
                if index >= 6 {
                    print("LINE_TIMING \(index) \(applied - started) \(rendered - started)")
                }
            }
            XCTAssertEqual(fixture.refused, 0)
        }
    }
#endif
