import AppKit
import EditorKit
import Foundation
import MarkdownCore

// MARK: - Find & Replace Accessibility, UI State, Focus & Marked-Text Owners

/// Stable accessibility identifiers for in-document find chrome (`plainsong.editorFind.*`).
enum EditorFindAccessibility {
    static let bar = "plainsong.editorFind.bar"
    static let queryField = "plainsong.editorFind.queryField"
    static let matchCase = "plainsong.editorFind.matchCase"
    static let wholeWord = "plainsong.editorFind.wholeWord"
    static let matchCounter = "plainsong.editorFind.matchCounter"
    static let truncatedIndicator = "plainsong.editorFind.truncated"
    static let nextButton = "plainsong.editorFind.next"
    static let previousButton = "plainsong.editorFind.previous"
    static let doneButton = "plainsong.editorFind.done"
    // Replacement row (Replace PR H, `docs/editor-replace-gates.md` §5.1).
    static let replaceDisclosure = "plainsong.editorFind.replaceDisclosure"
    static let replaceRow = "plainsong.editorFind.replaceRow"
    static let replacementField = "plainsong.editorFind.replacementField"
    static let replacementFieldError = "plainsong.editorFind.replacementFieldError"
    static let replaceButton = "plainsong.editorFind.replace"
    static let replaceAllButton = "plainsong.editorFind.replaceAll"
    static let replaceProgress = "plainsong.editorFind.replaceProgress"
    static let replaceCancelButton = "plainsong.editorFind.replaceCancel"
    static let replaceStatus = "plainsong.editorFind.replaceStatus"
    static let replaceBlockedReason = "plainsong.editorFind.replaceBlockedReason"
    static let replaceOverflow = "plainsong.editorFind.replaceOverflow"
    static let queryFieldLabel = "Editor find query"
    static let queryFieldPlaceholder = "Find"
    static let replacementFieldLabel = "Replacement text"
    static let replacementFieldPlaceholder = "Replace"
}

/// Which find-bar control currently holds SwiftUI keyboard focus.
///
/// The bar's toggles and buttons are plain SwiftUI, so under Full Keyboard Access there is no
/// dedicated AppKit view to detect: macOS SwiftUI flattens the bar and the editor into one
/// hosting view, which is why an AppKit ancestor walk cannot tell "focus is on Aa" from
/// "focus is in the sidebar". Observing SwiftUI's own focus is the only reliable signal.
/// This is **observation only** — focus for the query field is still driven through the owned
/// AppKit `NSTextField`, per the WS3C precedent against `FocusState`-driven focus.
///
/// The disclosure and the replacement row's buttons are owned AppKit controls instead, whose
/// focus `EditorFindResponderSupport` reads directly; they never report here. Every report
/// change advances the Replace authority generation, so reporting them would make Tab onto
/// **Cancel** supersede the very plan the user is about to cancel.
enum EditorFindChromeFocus: Hashable { case matchCase, wholeWord, previous, next, done }

struct EditorFindUIState: Equatable {
    /// Whether the find bar is visible above the editor.
    var isBarVisible = false
    /// Query field text (source of truth for chrome; controller gets `TextSearchQuery`).
    var queryText = ""
    /// When true, case policy is `.sensitive`; when false, `.smart` (workspace-search Aa).
    var matchCase = false
    var wholeWord = false
    /// Monotonic focus request for the owned AppKit query field.
    var focusRequestID: UInt64 = 0
    /// Last focus request actually consumed by a **key** window's owned query field.
    ///
    /// App-owned, exactly like `WorkspaceSearchUIState.focusAppliedID`: a per-coordinator
    /// receipt would let a remounted bar replay a token that was already spent. Only a key
    /// window whose owned `NSTextField` is the real first responder may advance this.
    var focusAppliedID: UInt64 = 0
    /// Bumped whenever the field should select-all (⌘F show/re-focus).
    var selectAllRequestID: UInt64 = 0
    /// Last select-all request actually performed by a **key** window's owned query field.
    ///
    /// App-owned for the same reason as `focusAppliedID`: a coordinator-local receipt starts
    /// at zero in every new bar, so a remounted bar's first binding update would replay a
    /// spent select-all and the next keystroke would replace the whole query.
    var selectAllAppliedID: UInt64 = 0
    /// Highest request ID that was abandoned without becoming first responder
    /// (e.g. ⇧⌘F took focus, Escape closed the bar). Pending async closures for
    /// `requestID <= focusSupersededID` must no-op. Independent of workspace-search tokens.
    var focusSupersededID: UInt64 = 0
    /// Presentation of session counter (updated from controller).
    var matchCounterText = ""
    var isTruncated = false
    var hasActiveQuery = false
    /// Whether the replacement row is disclosed (`docs/editor-replace-gates.md` §5.1).
    /// Escape / Done keeps it; collapse, no document, and workspace close clear it.
    var isReplaceExpanded = false
    /// Literal replacement value. Retained across close, collapse, and file switch;
    /// cleared only on workspace close or switch.
    var replacementText = ""
    /// Validity of `replacementText`, computed when the value changes — never in a view body.
    var replacementValidity: EditorReplaceValueValidity = .valid

    /// `==` compares strings by canonical equivalence; the query and replacement are literal
    /// values, so a change between NFC and NFD spellings is still a change.
    func isLiterallyIdentical(to other: EditorFindUIState) -> Bool {
        self == other
            && ExactSourceText.matches(queryText, other.queryText)
            && ExactSourceText.matches(replacementText, other.replacementText)
            && ExactSourceText.matches(matchCounterText, other.matchCounterText)
    }

    /// Replace / Replace All may run only while the bar is visible **and** the row expanded.
    /// Hidden retained replacement text can never execute.
    var isReplaceRowActive: Bool {
        isBarVisible && isReplaceExpanded
    }

    mutating func requestFocusAndSelectAll() {
        focusRequestID &+= 1
        selectAllRequestID &+= 1
    }

    /// Abandon any unapplied focus request without advancing `focusRequestID`
    /// (so workspace-search / other owners keep token independence).
    mutating func supersedePendingFocus() {
        if focusRequestID > focusSupersededID { focusSupersededID = focusRequestID }
    }

    /// Live arbitration inputs for one focus attempt. Read fresh on every retry iteration —
    /// never captured across an `await`, because key-window and token state both move.
    struct FocusSnapshot: Equatable {
        var requestID, appliedID, supersededID, selectAllRequestID, selectAllAppliedID: UInt64
        var isBarVisible: Bool
    }

    var focusSnapshot: FocusSnapshot {
        FocusSnapshot(
            requestID: focusRequestID, appliedID: focusAppliedID, supersededID: focusSupersededID,
            selectAllRequestID: selectAllRequestID, selectAllAppliedID: selectAllAppliedID, isBarVisible: isBarVisible
        )
    }

    mutating func applySessionPresentation(_ session: EditorFindSession?) {
        guard let session else {
            matchCounterText = ""
            isTruncated = false
            hasActiveQuery = false
            return
        }
        hasActiveQuery = !session.query.pattern.isEmpty
        isTruncated = session.isTruncated
        if session.query.pattern.isEmpty {
            matchCounterText = ""
        } else if session.total == 0 {
            matchCounterText = "No results"
        } else {
            let ordinal = session.currentOrdinal ?? 0
            matchCounterText = "\(ordinal) / \(session.total)\(session.isTruncated ? "+" : "")"
        }
    }

    mutating func resetChromeKeepingQuery() {
        matchCounterText = ""
        isTruncated = false
    }

    mutating func closeBar() {
        isBarVisible = false
        supersedePendingFocus()
    }

    func makeSearchQuery() -> TextSearchQuery {
        TextSearchQuery(pattern: queryText, caseSensitivity: matchCase ? .sensitive : .smart, wholeWord: wholeWord)
    }
}

/// Pure focus arbitration for the owned find query field.
///
/// Mirrors `WorkspaceSearchFocusArbitration`: only a key window may apply a request, and
/// only when it is newer than both App-owned receipts. A background window must never
/// consume a token.
enum EditorFindFocusArbitration {
    static func shouldApplyFocus(
        requestID: UInt64, appliedID: UInt64, supersededID: UInt64, isKeyWindow: Bool
    ) -> Bool {
        isKeyWindow && requestID > 0 && requestID > appliedID && requestID > supersededID
    }

    /// Whether an attempt is still worth retrying: the request is current and neither
    /// consumed nor abandoned. Key-window state is deliberately excluded — a bar that has
    /// not mounted yet, or a window that is not key *yet*, must keep waiting.
    static func shouldKeepRetrying(requestID: UInt64, snapshot: EditorFindUIState.FocusSnapshot) -> Bool {
        snapshot.isBarVisible && snapshot.requestID == requestID
            && requestID > snapshot.appliedID && requestID > snapshot.supersededID
    }
}

/// The owned query and replacement fields register at mount and unregister at dismantle;
/// composition is read live only at command boundaries (Replace, Replace All's entry and
/// final recheck, and the bar's responder-chain Escape). The editor is the third owner and
/// is read through EditorKit instead (`docs/editor-replace-gates.md` §5.5).
@MainActor
final class EditorReplaceMarkedTextOwners {
    private struct Owner { weak var field: NSTextField? }
    private var owners: [ObjectIdentifier: Owner] = [:]
    var hasMarkedTextForTesting: (() -> Bool)?

    func register(_ field: NSTextField) {
        owners[ObjectIdentifier(field)] = Owner(field: field)
    }

    func unregister(_ field: NSTextField) {
        owners.removeValue(forKey: ObjectIdentifier(field))
    }

    func hasMarkedText(in window: ObjectIdentifier) -> Bool {
        if hasMarkedTextForTesting?() == true { return true }
        return owners.values.contains { owner in
            guard let field = owner.field, let fieldWindow = field.window,
                  ObjectIdentifier(fieldWindow) == window,
                  let editor = field.currentEditor() as? NSTextView
            else { return false }
            return editor.hasMarkedText()
        }
    }
}

/// Cached editor selection for ⌘E / caret anchor.
///
/// Scoped to one document identity **and one source revision**: offsets only mean anything
/// against the exact text they were read from, so a same-URL Reload must invalidate them the
/// same way a document switch does.
struct EditorFindCachedSelection: Equatable {
    let documentIdentity: EditorDocumentIdentity?
    let sourceRevision: Int
    let range: NSRange
}

/// One window's in-document find runtime (controller + chrome bookkeeping), stored on
/// `WindowState`. UI chrome is published by reassigning `ui` through AppState accessors.
@MainActor
final class EditorFindHost {
    let controller = EditorFindController()
    /// Monotonic Replace authority generation and its diagnostics (Replace PR E). App-global:
    /// the registry owns it and injects it (`docs/window-state-gates.md` §3.2).
    let replaceAuthority: EditorReplaceAuthorityState
    let replaceBatch = EditorReplaceBatchRuntime()
    let replaceMarkedTextOwners = EditorReplaceMarkedTextOwners()
    var ui = EditorFindUIState()
    /// Materialized once per controller session change so ordinary SwiftUI updates do not map
    /// the retained (up to 10,000) match list back into `NSRange`s again.
    var matchHighlightRequest: EditorFindMatchHighlightRequest?
    var presentationTask: Task<Void, Never>?
    /// Find navigations up to this ID were published on `editorNavigationCommand` or superseded.
    var lastPublishedFindNavigationID: UInt64?
    /// Selection snapshot for ⌘E / caret — never reuse across document identities or revisions.
    var latestKnownEditorSelection: EditorFindCachedSelection?
    /// Ensures `onSessionDidChange` is wired once to AppState.
    var didInstallSessionObserver = false
    /// Reported SwiftUI find-bar focus, **keyed by window number**.
    ///
    /// Each window has its own host, so there is normally one entry. The key ties a report to
    /// the window that made it, so it counts only while that window is key. A window clears
    /// only its own entry; every entry is dropped
    /// only where the bar itself goes away (Escape / Done, last document closed, workspace
    /// closed) — **not** on an ordinary document switch, which keeps the bar open per F4b.
    var chromeFocusByWindow: [Int: EditorFindChromeFocus] = [:]
    /// Test seam: when non-`nil`, replaces key-window first-responder eligibility checks.
    var commandContextOverride: Bool?
    /// Test seam: when non-`nil`, stands in for `NSApp.keyWindow?.windowNumber`.
    ///
    /// Only *which window is key* is stubbed — the report-versus-key comparison that decides
    /// eligibility still runs, so a cross-window regression is observable.
    var keyWindowNumberOverride: Int?
    /// Test seam: when non-`nil`, stands in for `NSApp.keyWindow` in the AppKit responder
    /// branch of `isEditorFindCommandContextActive()`. The window's real first responder is
    /// still inspected; only which window is key is designated (hosted tests cannot make a
    /// window really key). An installed override is authoritative even when it returns `nil`.
    var keyWindowOverride: (() -> NSWindow?)?
    /// Last result or refusal shown in the replacement row; `nil` when nothing applies.
    var replaceStatus: EditorReplaceStatus?
    /// Advanced by every row action and by every lifecycle reset, so a Replace All that
    /// finishes after either never writes a stale message into the row.
    var replaceStatusSerial: UInt64 = 0
    var replaceAllTask: Task<Void, Never>?
    /// Spoken copy of the last announced status, for tests; announcements are fire-and-forget.
    var lastReplaceAnnouncement: String?
    var didInstallReplacePresentation = false
    var didAnnounceReplacePreparation = false
    var isBlockedStatusCheckPending = false
    var isReplacePresentationPublishPending = false

    #if DEBUG
        private(set) var replaceBarTrace: [String] = []
        /// Last row-model signature traced, so a stable visible state does not flood the
        /// 64-entry buffer with identical `rowModel` entries on every publish.
        var lastTracedRowModelSignature: String?
    #endif

    /// Records one `replaceBarTrace` entry with a monotonic uptime stamp and the call site.
    /// A no-op outside DEBUG; never consulted for behavior.
    func traceReplaceBarAction(
        _ message: @autoclosure () -> String, fileID: StaticString = #fileID, line: UInt = #line
    ) {
        #if DEBUG
            if replaceBarTrace.count >= 64 { replaceBarTrace.removeFirst(replaceBarTrace.count - 63) }
            let ms = Int(ProcessInfo.processInfo.systemUptime * 1000)
            replaceBarTrace.append("+\(ms)ms \(message()) (\(fileID):\(line))")
        #endif
    }

    /// `traceReplaceBarAction` for the detached preparation worker: the entry lands on the
    /// next main turn, ordered behind anything already queued there.
    nonisolated func traceReplaceBarActionOffMain(_ message: @autoclosure () -> String) {
        #if DEBUG
            let msg = message()
            Task { @MainActor in traceReplaceBarAction(msg) }
        #endif
    }

    init(replaceAuthority: EditorReplaceAuthorityState) {
        self.replaceAuthority = replaceAuthority
        // An authority advance supersedes every plan; a preparing one stops at once instead
        // of draining to a refusal behind a still-visible progress label. One trace entry
        // per advance, with the advancing call site attributed.
        replaceAuthority.observeAdvances(from: self) { [weak self, weak replaceBatch] fileID, line in
            let gen = self?.replaceAuthority.generation ?? 0
            let superseded = replaceBatch?.isPreparing ?? false
            self?.traceReplaceBarAction(
                "authorityAdvance gen=\(gen) supersededPreparing=\(superseded)",
                fileID: fileID, line: line
            )
            replaceBatch?.supersedeIfPreparing()
        }
    }

    deinit {
        presentationTask?.cancel()
        replaceAllTask?.cancel()
    }
}
