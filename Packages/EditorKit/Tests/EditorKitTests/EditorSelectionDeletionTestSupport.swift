import AppKit
@testable import EditorKit
import ObjectiveC
import STTextView
import XCTest

/// Cut (⌘X) and Edit ▸ Delete, as the menu sends them.
enum SelectionDeletionCommand: CaseIterable {
    case delete
    case cut

    @MainActor
    func perform(in textView: MarkdownSTTextView) {
        switch self {
        case .delete:
            textView.delete(nil)
        case .cut:
            PrivateGeneralPasteboard.replacing { _ in textView.cut(nil) }
        }
    }
}

/// Cut and Copy write to the general pasteboard. Tests give them a private one, so a local
/// run never reads or replaces what the user copied.
@MainActor
enum PrivateGeneralPasteboard {
    static func replacing(_ body: (NSPasteboard) throws -> Void) rethrows {
        guard let getter = class_getClassMethod(NSPasteboard.self, #selector(getter: NSPasteboard.general)) else {
            XCTFail("NSPasteboard.general has no class method")
            return
        }
        let pasteboard = NSPasteboard.withUniqueName()
        let replacement: @convention(block) (AnyObject) -> NSPasteboard = { _ in pasteboard }
        let original = method_setImplementation(getter, imp_implementationWithBlock(replacement))
        defer {
            imp_removeBlock(method_setImplementation(getter, original))
            pasteboard.releaseGlobally()
        }
        try body(pasteboard)
    }
}

@MainActor
enum EditorSelectionDeletionTestSupport {
    typealias Fixture = EditorReplaceBatchSpikeSupport.Fixture

    /// `ranges` as separate selections, or as one selection with several ranges.
    static func makeFixture(
        _ source: String,
        selecting ranges: [NSRange],
        inOneSelection: Bool = false,
        enableWYSIWYG: Bool = false
    ) throws -> Fixture {
        let fixture = try EditorReplaceBatchSpikeSupport.makeFixture(source: source, enableWYSIWYG: enableWYSIWYG)
        try select(ranges, inOneSelection: inOneSelection, in: fixture)
        return fixture
    }

    static func select(_ ranges: [NSRange], inOneSelection: Bool = false, in fixture: Fixture) throws {
        let textView = fixture.textView
        let textRanges = try ranges.map { try XCTUnwrap(NSTextRange($0, in: textView.textContentManager)) }
        textView.textLayoutManager.textSelections = inOneSelection
            ? [NSTextSelection(textRanges, affinity: .downstream, granularity: .character)]
            : textRanges.map { NSTextSelection(range: $0, affinity: .downstream, granularity: .character) }
    }

    static func selections(in fixture: Fixture) -> [NSRange] {
        fixture.textView.textLayoutManager.textSelections.flatMap(\.textRanges).map {
            NSRange($0, in: fixture.textView.textContentManager)
        }
    }

    /// The first occurrence of each string, in the order given.
    static func ranges(of strings: String..., in source: String) -> [NSRange] {
        strings.map { (source as NSString).range(of: $0) }
    }

    static func text(in fixture: Fixture) -> String {
        EditorReplaceBatchSpikeSupport.viewText(in: fixture.textView)
    }
}
