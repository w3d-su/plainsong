import AppKit
import Foundation
import MarkdownCore
import os
import STTextView

/// Production App installs these so `STTextView` responder-chain selectors open the find bar.
@MainActor
public enum EditorFindActionHooks {
    public static var showFind, findNext, findPrevious, useSelectionForFind: ((NSWindow?) -> Void)?
    /// Escape delivered to the editor. Returns `true` when the find bar consumed it, so the
    /// editor can fall through to its own `cancelOperation:` behaviour when it did not.
    public static var cancelFind: ((NSWindow?) -> Bool)?
}

/// A find command App can send to the focused editor.
public enum EditorFindCommand: Equatable, Sendable { case show, next, previous, useSelection }

/// Sends find commands down the AppKit responder chain without exposing `STTextView`.
@MainActor
public enum EditorFindCommandDispatcher {
    /// Returns `true` when a responder accepted the command.
    @discardableResult
    public static func send(_ command: EditorFindCommand) -> Bool {
        let target = NSApplication.shared.target(forAction: selector(for: command), to: nil, from: nil)
        guard let editor = target as? NSView,
              isDeliverable(toEditorIn: editor.window, keyWindow: EditorReplaceCommandDispatcher.keyWindow)
        else { return false }
        return send(command, to: editor)
    }

    /// An editor may take a find command only from its own window, or from a sheet or child
    /// window of it (those resolve to their workspace window, project-reference.md §4).
    static func isDeliverable(toEditorIn editorWindow: NSWindow?, keyWindow: NSWindow?) -> Bool {
        guard let editorWindow, let keyWindow else { return false }
        return sequence(first: keyWindow) { $0.sheetParent ?? $0.parent }.prefix(16).contains { $0 === editorWindow }
    }

    /// Delivery to an explicit target, for tests that cannot rely on a runner's key window.
    ///
    /// Uses `NSApplication.shared` rather than `NSApp`: the latter is `nil` until something
    /// has instantiated the application, which in a unit-test process depends on test order.
    @discardableResult
    static func send(_ command: EditorFindCommand, to target: AnyObject?) -> Bool {
        NSApplication.shared.sendAction(selector(for: command), to: target, from: nil)
    }

    /// Internal so a test can ask `NSApplication.target(forAction:)` whether an editor is
    /// reachable, instead of inferring it from ambient responder state.
    static func selector(for command: EditorFindCommand) -> Selector {
        switch command {
        case .show: #selector(STTextView.plainsongShowFind(_:))
        case .next: #selector(STTextView.plainsongFindNext(_:))
        case .previous: #selector(STTextView.plainsongFindPrevious(_:))
        case .useSelection: #selector(STTextView.plainsongUseSelectionForFind(_:))
        }
    }
}

/// Test seam: holds off-main match work until `release()` for deterministic stale-completion races.
final class EditorFindMatchHold: Sendable {
    private struct State {
        var isHeld = true
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    var waiterCount: Int {
        state.withLock { $0.waiters.count }
    }

    func waitIfHeld() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            if state.withLock({ cur in if cur.isHeld {
                cur.waiters.append(cont)
                return false
            }
            return true }) {
                cont.resume()
            }
        }
    }

    func release() {
        state.withLock { cur -> [CheckedContinuation<Void, Never>] in
            cur.isHeld = false
            defer { cur.waiters = [] }
            return cur.waiters
        }.forEach { $0.resume() }
    }
}

#if DEBUG
    /// Counts `plainsongShowFind:` deliveries to the focused editor, so tests can prove a
    /// SwiftUI `⌘F` menu item reaches the editor through the responder chain (the F0 spike;
    /// the production find bar is `EditorFindActionHooks` + App's `EditorFindCommandDelivery`).
    ///
    /// Internal, and recorded in DEBUG builds only: nothing outside EditorKit's tests reads it.
    @MainActor
    enum EditorFindSpike {
        /// Monotonic count of successful `plainsongShowFind:` deliveries (tests / diagnostics).
        private(set) static var fireCount: UInt64 = 0, lastFireDate: Date?, lastOriginatingWindowNumber: Int?
        static func reset() {
            fireCount = 0
            lastFireDate = nil
            lastOriginatingWindowNumber = nil
        }

        /// Records a fire. Called only from the focused editor's responder-chain selector.
        static func recordFire(window: NSWindow? = nil) {
            fireCount &+= 1
            lastFireDate = Date()
            lastOriginatingWindowNumber = window?.windowNumber
        }
    }
#endif

@MainActor
extension STTextView {
    /// Find commands delivered through the AppKit responder chain (same shape as Format).
    /// Production App installs `EditorFindActionHooks` from `PlainsongApp` init.
    /// Internal: App sends them through `EditorFindCommandDispatcher`, which also keeps
    /// them inside the key window.
    @objc func plainsongShowFind(_: Any?) {
        #if DEBUG
            EditorFindSpike.recordFire(window: window)
        #endif
        EditorFindActionHooks.showFind?(window)
    }

    @objc func plainsongFindNext(_: Any?) {
        EditorFindActionHooks.findNext?(window)
    }

    @objc func plainsongFindPrevious(_: Any?) {
        EditorFindActionHooks.findPrevious?(window)
    }

    @objc func plainsongUseSelectionForFind(_: Any?) {
        EditorFindActionHooks.useSelectionForFind?(window)
    }
}

/// Find-match highlight requested by App for the focused editor (presentation only).
public struct EditorFindMatchHighlightRequest: Equatable, Sendable {
    public let generation: UInt64, matches: [NSRange], currentIndex: Int?
    public init(generation: UInt64, matches: [NSRange], currentIndex: Int?) {
        self.generation = generation
        self.matches = matches
        self.currentIndex = currentIndex
    }

    public static let none = EditorFindMatchHighlightRequest(generation: 0, matches: [], currentIndex: nil)
}

/// Marker carried by backing ranges that show a find-match highlight (NSObject identity preserves boundaries).
final class EditorFindMatchHighlightMarker: NSObject {
    static let attribute = NSAttributedString.Key("app.plainsong.editorFind.matchHighlight")
    /// Original `.backgroundColor` stored as an attributed-string run while find paints over it.
    ///
    /// This must be a separate attribute rather than an `NSRange` inside the marker value:
    /// `NSTextStorage` moves, expands, shrinks, and splits attribute runs with character edits,
    /// while ranges captured inside an arbitrary object stay frozen at decoration time.
    static let coveredBackgroundAttribute = NSAttributedString.Key("app.plainsong.editorFind.coveredBackground")
    enum Role: Equatable { case current, other }
    let role: Role, generation: UInt64
    init(role: Role, generation: UInt64) {
        self.role = role
        self.generation = generation
    }
}

/// Applies, clears, and preserves find-match decoration on a text storage.
@MainActor
enum EditorFindMatchHighlight {
    typealias Marker = EditorFindMatchHighlightMarker
    typealias CoveredBackground = (range: NSRange, color: NSColor)
    struct PreviousHighlightState {
        var request: EditorFindMatchHighlightRequest?
        let decoratedSpan: NSRange?
        var materialisation: NSRange?
    }

    /// How far beyond the visible range decoration is materialised, so small scrolls do not
    /// immediately expose undecorated matches.
    static let visibleRangePadding = 2000

    /// Background colour for a role. System colours so both appearances follow the OS.
    static func backgroundColor(for role: Marker.Role) -> NSColor {
        role == .current ? .findHighlightColor : .unemphasizedSelectedTextBackgroundColor
    }

    @discardableResult
    static func apply(
        _ request: EditorFindMatchHighlightRequest?, visibleRange: NSRange?,
        previouslyDecorated: NSRange?, to textStorage: NSTextStorage
    ) -> NSRange? {
        apply(request, previous: .init(decoratedSpan: previouslyDecorated), visibleRange: visibleRange, to: textStorage)
    }

    /// Replaces find decoration with `request`, binary-searching sorted matches in the padded
    /// viewport and using an O(1) 2-range fast path when `⌘G` steps only `currentIndex`.
    @discardableResult
    static func apply(
        _ request: EditorFindMatchHighlightRequest?, previous: PreviousHighlightState,
        visibleRange: NSRange?, to textStorage: NSTextStorage
    ) -> NSRange? {
        let len = textStorage.length, mat = materialisationRange(for: visibleRange, storageLength: len)
        if let req = request, let prev = previous.request, previous.materialisation == mat,
           prev.generation == req.generation, prev.matches == req.matches, previous.decoratedSpan != nil
        {
            return updateCurrentMatchOnly(
                request: req, previousIndex: prev.currentIndex, materialisation: mat,
                previouslyDecorated: previous.decoratedSpan, in: textStorage
            )
        }
        textStorage.beginEditing()
        defer { textStorage.endEditing() }
        clear(in: textStorage, searching: [previous.decoratedSpan, mat].compactMap { $0 })
        guard let req = request, !req.matches.isEmpty, mat.length > 0 else { return nil }
        var low = 0, high = req.matches.count
        if req.matches.count > 32 {
            while low < high {
                let mid = low + (high - low) / 2, item = req.matches[mid]
                let (end, ov) = item.location.addingReportingOverflow(max(0, item.length))
                if item.location >= 0, !ov, end <= mat.location { low = mid + 1 } else { high = mid }
            }
        }
        let winEnd = NSMaxRange(mat)
        var decorated: NSRange?
        for idx in low ..< req.matches.count {
            let match = req.matches[idx]
            if req.matches.count > 32, match.location >= winEnd { break }
            guard match.length > 0, match.fits(inUTF16Length: len), match.intersects(mat) else { continue }
            let role: Marker.Role = idx == req.currentIndex ? .current : .other
            decorate(range: match, role: role, generation: req.generation, in: textStorage)
            decorated = decorated.map { NSUnionRange($0, match) } ?? match
        }
        return decorated
    }

    /// The span decoration is materialised in: the padded visible range, or the whole storage
    /// when the viewport is unknown (no reporter attached yet).
    static func materialisationRange(for visibleRange: NSRange?, storageLength: Int) -> NSRange {
        let safe = max(0, storageLength)
        guard let vis = visibleRange, vis.location != NSNotFound else { return NSRange(0, safe) }
        guard vis.location >= 0, vis.location <= safe, vis.length >= 0 else { return NSRange(0, 0) }
        let visEnd = vis.location + min(vis.length, safe - vis.location)
        let start = vis.location - min(vis.location, visibleRangePadding)
        let end = visEnd + min(safe - visEnd, visibleRangePadding)
        return end > start ? NSRange(start, end - start) : NSRange(0, 0)
    }

    /// Overflow-safe containment for viewport/materialisation bookkeeping.
    static func range(_ outer: NSRange, contains inner: NSRange) -> Bool {
        outer.containsRange(inner)
    }

    static func range(
        _ tracked: NSRange, afterEditing edited: NSRange, changeInLength: Int, storageLength: Int
    ) -> NSRange? {
        guard tracked.location >= 0, tracked.length >= 0, edited.location >= 0, edited.length >= 0 else { return nil }
        let (trackedEnd, ov1) = tracked.location.addingReportingOverflow(tracked.length)
        let (postEnd, ov2) = edited.location.addingReportingOverflow(edited.length)
        let (repLen, ov3) = edited.length.subtractingReportingOverflow(changeInLength)
        let (repEnd, ov4) = edited.location.addingReportingOverflow(repLen)
        guard !ov1, !ov2, !ov3, !ov4, repLen >= 0 else { return nil }
        let transformed: NSRange
        if repEnd < tracked.location || (repEnd == tracked.location && repLen > 0) {
            let (loc, ov) = tracked.location.addingReportingOverflow(changeInLength)
            guard !ov else { return nil }
            transformed = NSRange(loc, tracked.length)
        } else if edited.location > trackedEnd || (edited.location == trackedEnd && repLen > 0) {
            transformed = tracked
        } else {
            let (shiftedEnd, ov) = trackedEnd.addingReportingOverflow(changeInLength)
            let low = min(tracked.location, edited.location), high = max(postEnd, shiftedEnd)
            guard !ov, high >= low else { return nil }
            transformed = NSRange(low, high - low)
        }
        let clamped = transformed.clamped(toLength: max(0, storageLength))
        return clamped.length > 0 ? clamped : nil
    }

    /// Removes find decoration and puts back whatever background it covered.
    ///
    /// `searchRange` bounds the enumeration; `nil` searches the whole storage, which is correct
    /// but walks every syntax run in the document. Callers that know where they decorated should
    /// say so.
    ///
    /// Restoring the covered background matters because syntax highlighting owns
    /// `.backgroundColor` for inline code, fenced blocks, and frontmatter. Removing it outright
    /// stripped that styling from any match that overlapped one, and nothing recomputes it when
    /// the find bar closes.
    static func clear(in textStorage: NSTextStorage, searching searchRange: NSRange? = nil) {
        clear(in: textStorage, searching: [searchRange ?? NSRange(0, textStorage.length)])
    }

    /// Clears several independent windows without enumerating the gaps between them.
    @discardableResult
    static func clear(in textStorage: NSTextStorage, searching searchRanges: [NSRange]) -> Int {
        let len = textStorage.length
        let sorted = searchRanges.map { $0.clamped(toLength: len) }.filter { $0.length > 0 }
            .sorted { $0.location < $1.location }
        var bounds: [NSRange] = []
        for cand in sorted {
            if let last = bounds.last, last.location + last.length >= cand.location {
                bounds[bounds.count - 1] = NSUnionRange(last, cand)
            } else { bounds.append(cand) }
        }
        guard !bounds.isEmpty else { return 0 }
        let attr = Marker.attribute, covAttr = Marker.coveredBackgroundAttribute, ts = textStorage
        var matchRanges: [NSRange] = [], covRanges: [NSRange] = [], covered: [CoveredBackground] = []
        for bound in bounds {
            ts.enumerateAttribute(attr, in: bound) { val, sub, _ in if val != nil { matchRanges.append(sub) } }
            ts.enumerateAttribute(covAttr, in: bound) { val, sub, _ in if val != nil { covRanges.append(sub) } }
        }
        for range in matchRanges {
            ts.enumerateAttribute(covAttr, in: range) { val, sub, _ in
                if let color = val as? NSColor { covered.append((sub, color)) }
            }
            ts.removeAttribute(attr, range: range)
            ts.removeAttribute(.backgroundColor, range: range)
        }
        covRanges.forEach { ts.removeAttribute(covAttr, range: $0) }
        for item in covered where item.range.clamped(toLength: len).length > 0 {
            ts.addAttribute(.backgroundColor, value: item.color, range: item.range.clamped(toLength: len))
        }
        return bounds.reduce(0) { $0 + $1.length }
    }

    /// Collects markers so they can survive a `setAttributes` pass (F8).
    static func collect(in textStorage: NSTextStorage, range: NSRange) -> [(range: NSRange, marker: Marker)] {
        var out: [(range: NSRange, marker: Marker)] = []
        if range.length > 0 {
            textStorage.enumerateAttribute(Marker.attribute, in: range) { val, sub, _ in
                if let mk = val as? Marker { out.append((sub, mk)) }
            }
        }
        return out
    }

    static func restore(_ markers: [(range: NSRange, marker: Marker)], in textStorage: NSTextStorage) {
        for item in markers {
            let dest = item.range.clamped(toLength: textStorage.length), mk = item.marker
            if dest.length > 0 { decorate(range: dest, role: mk.role, generation: mk.generation, in: textStorage) }
        }
    }

    private static func updateCurrentMatchOnly(
        request: EditorFindMatchHighlightRequest, previousIndex: Int?, materialisation: NSRange,
        previouslyDecorated: NSRange?, in textStorage: NSTextStorage
    ) -> NSRange? {
        guard previousIndex != request.currentIndex else { return previouslyDecorated }
        let len = textStorage.length, pairs: [(Int?, Marker.Role)] = [
            (previousIndex, .other),
            (request.currentIndex, .current),
        ]
        let targets: [(NSRange, Marker.Role)] = pairs.compactMap { idx, role in
            guard let idx, request.matches.indices.contains(idx) else { return nil }
            let hit = request.matches[idx]
            return hit.length > 0 && hit.fits(inUTF16Length: len) && hit.intersects(materialisation) ? (hit, role) : nil
        }
        guard !targets.isEmpty else { return previouslyDecorated }
        textStorage.beginEditing()
        for (range, role) in targets {
            clear(in: textStorage, searching: [range])
            decorate(range: range, role: role, generation: request.generation, in: textStorage)
        }
        textStorage.endEditing()
        return previouslyDecorated
    }

    private static func decorate(
        range: NSRange, role: Marker.Role, generation: UInt64, in textStorage: NSTextStorage
    ) {
        let covAttr = Marker.coveredBackgroundAttribute
        var covered: [CoveredBackground] = []
        textStorage.enumerateAttribute(.backgroundColor, in: range) { val, sub, _ in
            if let color = val as? NSColor { covered.append((sub, color)) }
        }
        textStorage.removeAttribute(covAttr, range: range)
        covered.forEach { textStorage.addAttribute(covAttr, value: $0.color, range: $0.range) }
        let mk = Marker(role: role, generation: generation)
        textStorage.addAttribute(Marker.attribute, value: mk, range: range)
        textStorage.addAttribute(.backgroundColor, value: backgroundColor(for: role), range: range)
    }
}
