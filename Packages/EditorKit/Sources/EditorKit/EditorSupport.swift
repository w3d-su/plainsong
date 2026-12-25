import AppKit
import Foundation
import MarkdownCore
import os
@_exported import SyntaxKit

/// Stable accessibility identifiers exported by EditorKit for app-level focus routing and UI
/// automation.
public enum EditorAccessibility {
    public static let textViewIdentifier = "plainsong.editor.textView"
}

typealias EditorScrollLineIndex = SourceLineIndex
typealias MarkdownSyntaxParser = SyntaxKit.MarkdownSyntaxParser
typealias MarkdownSyntaxToken = SyntaxKit.MarkdownSyntaxToken
typealias WYSIWYGFoldPlan = SyntaxKit.WYSIWYGFoldPlan
typealias WYSIWYGFoldRegion = SyntaxKit.WYSIWYGFoldRegion
typealias WYSIWYGFoldParser = SyntaxKit.WYSIWYGFoldParser

/// Compatibility alias for `AppTests` (`EditorKeepMineHostedPresentationTests`).
enum ExactUTF16Text {
    static func matches(_ lhs: String, _ rhs: String) -> Bool {
        ExactSourceText.matches(lhs, rhs)
    }
}

/// Thread-safe `NotificationCenter` observer token. `cancel()` and `deinit` synchronize via
/// `OSAllocatedUnfairLock` so teardown on any thread is Swift 6 data-race free.
final class NotificationToken: Sendable {
    private struct Box: @unchecked Sendable { let observer: NSObjectProtocol }
    private let token: OSAllocatedUnfairLock<Box?>

    init(_ observer: NSObjectProtocol? = nil) {
        token = OSAllocatedUnfairLock(initialState: observer.map(Box.init))
    }

    func set(_ observer: NSObjectProtocol) {
        let box = Box(observer: observer)
        let previous = token.withLock { current -> Box? in
            defer { current = box }
            return current
        }
        if let previous { NotificationCenter.default.removeObserver(previous.observer) }
    }

    func cancel() {
        let existing = token.withLock { current -> Box? in
            defer { current = nil }
            return current
        }
        if let existing { NotificationCenter.default.removeObserver(existing.observer) }
    }

    deinit {
        cancel()
    }
}

extension NSRange {
    func clamped(toLength length: Int) -> NSRange {
        guard location != NSNotFound else { return NSRange(location: 0, length: 0) }
        return clipped(toUTF16Length: length)
    }

    func offset(by delta: Int) -> NSRange {
        NSRange(location: location + delta, length: length)
    }

    func intersects(_ other: NSRange) -> Bool {
        NSIntersectionRange(self, other).length > 0
    }
}

/// Debounced highlighter output. Equality is by revision so SwiftUI diffing never compares
/// attributed text. Production carries zero-bridge style runs; tests may pass `AttributedString`.
struct HighlightedText: Equatable {
    enum Payload {
        case runs(MarkdownHighlightResult)
        case attributed(AttributedString)
    }

    let revision: Int
    let range: NSRange
    let payload: Payload
    let foldPlan: WYSIWYGFoldPlan?

    init(revision: Int, result: MarkdownHighlightResult) {
        self.revision = revision
        range = result.range
        payload = .runs(result)
        foldPlan = result.foldPlan
    }

    init(revision: Int, range: NSRange, text: AttributedString, foldPlan: WYSIWYGFoldPlan? = nil) {
        self.revision = revision
        self.range = range
        payload = .attributed(text)
        self.foldPlan = foldPlan
    }

    init(revision: Int, text: AttributedString, foldPlan: WYSIWYGFoldPlan? = nil) {
        self.revision = revision
        payload = .attributed(text)
        self.foldPlan = foldPlan
        range = NSRange(location: 0, length: NSAttributedString(text).length)
    }

    var text: AttributedString {
        switch payload {
        case let .runs(result): result.text
        case let .attributed(attributed): attributed
        }
    }

    var sourceString: String {
        switch payload {
        case let .runs(result): result.sourceFragment
        case let .attributed(attributed): NSAttributedString(attributed).string
        }
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.revision == rhs.revision
    }
}
