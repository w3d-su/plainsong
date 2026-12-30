import AppKit
import EditorKit
import Foundation
import MarkdownCore

enum EditorFindAccessibility {
    static let bar = "plainsong.editorFind.bar", queryField = "plainsong.editorFind.queryField"
    static let matchCase = "plainsong.editorFind.matchCase", wholeWord = "plainsong.editorFind.wholeWord"
    static let matchCounter = "plainsong.editorFind.matchCounter", truncatedIndicator = "plainsong.editorFind.truncated"
    static let nextButton = "plainsong.editorFind.next", previousButton = "plainsong.editorFind.previous"
    static let doneButton = "plainsong.editorFind.done", replaceDisclosure = "plainsong.editorFind.replaceDisclosure"
    static let replaceRow = "plainsong.editorFind.replaceRow", replaceButton = "plainsong.editorFind.replace"
    static let replacementField = "plainsong.editorFind.replacementField"
    static let replacementFieldError = "plainsong.editorFind.replacementFieldError"
    static let replaceAllButton = "plainsong.editorFind.replaceAll"
    static let replaceStatus = "plainsong.editorFind.replaceStatus"
    static let replaceProgress = "plainsong.editorFind.replaceProgress"
    static let replaceCancelButton = "plainsong.editorFind.replaceCancel"
    static let replaceOverflow = "plainsong.editorFind.replaceOverflow"
    static let replaceBlockedReason = "plainsong.editorFind.replaceBlockedReason"
    static let queryFieldLabel = "Editor find query", queryFieldPlaceholder = "Find"
    static let replacementFieldLabel = "Replacement text", replacementFieldPlaceholder = "Replace"
}

enum EditorFindChromeFocus: Hashable { case matchCase, wholeWord, previous, next, done }

struct EditorFindUIState: Equatable {
    var isBarVisible = false, queryText = "", matchCase = false, wholeWord = false
    var focusRequestID: UInt64 = 0, focusAppliedID: UInt64 = 0, selectAllRequestID: UInt64 = 0
    var selectAllAppliedID: UInt64 = 0, focusSupersededID: UInt64 = 0
    var matchCounterText = "", isTruncated = false, hasActiveQuery = false, isReplaceExpanded = false
    var replacementText = ""; var replacementValidity: EditorReplaceValueValidity = .valid
    var isReplaceRowActive: Bool {
        isBarVisible && isReplaceExpanded
    }

    struct FocusSnapshot: Equatable {
        var requestID, appliedID, supersededID, selectAllRequestID, selectAllAppliedID: UInt64; var isBarVisible: Bool
    }

    var focusSnapshot: FocusSnapshot {
        .init(requestID: focusRequestID, appliedID: focusAppliedID, supersededID: focusSupersededID,
              selectAllRequestID: selectAllRequestID, selectAllAppliedID: selectAllAppliedID,
              isBarVisible: isBarVisible)
    }

    func makeQuery() -> TextSearchQuery {
        .init(pattern: queryText, caseSensitivity: matchCase ? .sensitive : .smart, wholeWord: wholeWord)
    }

    func isLiterallyIdentical(to other: EditorFindUIState) -> Bool {
        self == other && ExactSourceText.matches(queryText, other.queryText)
            && ExactSourceText.matches(replacementText, other.replacementText)
            && ExactSourceText.matches(matchCounterText, other.matchCounterText)
    }

    mutating func requestFocusAndSelectAll() {
        focusRequestID &+= 1; selectAllRequestID &+= 1
    }

    mutating func supersedePendingFocus() {
        if focusRequestID > focusSupersededID { focusSupersededID = focusRequestID }
    }

    mutating func applySessionPresentation(_ session: EditorFindSession?) {
        guard let session else { matchCounterText = ""; isTruncated = false; hasActiveQuery = false; return }
        hasActiveQuery = !session.query.pattern.isEmpty; isTruncated = session.isTruncated
        matchCounterText = session.query.pattern.isEmpty ? "" : session.total == 0 ? "No results"
            : "\(session.currentOrdinal ?? 0) / \(session.total)\(session.isTruncated ? "+" : "")"
    }
}

enum EditorFindFocusArbitration {
    static func shouldApplyFocus(
        requestID: UInt64, appliedID: UInt64, supersededID: UInt64, isKeyWindow: Bool
    ) -> Bool {
        isKeyWindow && requestID > 0 && requestID > appliedID && requestID > supersededID
    }

    static func shouldKeepRetrying(requestID: UInt64, snapshot: EditorFindUIState.FocusSnapshot) -> Bool {
        snapshot.isBarVisible && snapshot.requestID == requestID
            && requestID > snapshot.appliedID && requestID > snapshot.supersededID
    }
}

typealias WorkspaceSearchFocusArbitration = EditorFindFocusArbitration

@MainActor final class EditorReplaceMarkedTextOwners {
    private struct Owner { weak var field: NSTextField? }
    private var owners: [ObjectIdentifier: Owner] = [:]
    var hasMarkedTextForTesting: (() -> Bool)?
    func set(_ field: NSTextField, mounted: Bool) {
        owners[ObjectIdentifier(field)] = mounted ? Owner(field: field) : nil
    }

    func hasMarkedText(in window: ObjectIdentifier) -> Bool {
        hasMarkedTextForTesting?() == true || owners.values.contains {
            guard let field = $0.field, let win = field.window, ObjectIdentifier(win) == window else { return false }
            return (field.currentEditor() as? NSTextView)?.hasMarkedText() == true
        }
    }
}

struct EditorFindCachedSelection: Equatable {
    let documentIdentity: EditorDocumentIdentity?; let sourceRevision: Int; let range: NSRange
}

@MainActor final class EditorFindHost {
    let controller = EditorFindController(), replaceBatch = EditorReplaceBatchRuntime()
    let replaceMarkedTextOwners = EditorReplaceMarkedTextOwners(), replaceAuthority: EditorReplaceAuthorityState
    var ui = EditorFindUIState(), chromeFocusByWindow: [Int: EditorFindChromeFocus] = [:]
    var matchHighlightRequest: EditorFindMatchHighlightRequest?, lastPublishedFindNavigationID: UInt64?
    var latestKnownEditorSelection: EditorFindCachedSelection?, commandContextOverride: Bool?
    var keyWindowNumberOverride: Int?, keyWindowOverride: (() -> NSWindow?)?, replaceStatus: EditorReplaceStatus?
    var replaceAllTask: Task<Void, Never>?, lastReplaceAnnouncement: String?, replaceStatusSerial: UInt64 = 0
    var didInstallSessionObserver = false, didInstallReplacePresentation = false, didAnnounceReplacePreparation = false
    var isBlockedStatusCheckPending = false, isReplacePresentationPublishPending = false
    #if DEBUG
        private(set) var replaceBarTrace: [String] = []; var lastTracedRowModelSignature: String?
    #endif

    func traceReplaceBarAction(_ msg: @autoclosure () -> String, fileID: StaticString = #fileID, line: UInt = #line) {
        #if DEBUG
            if replaceBarTrace.count >= 64 { replaceBarTrace.removeFirst(replaceBarTrace.count - 63) }
            replaceBarTrace
                .append("+\(Int(ProcessInfo.processInfo.systemUptime * 1000))ms \(msg()) (\(fileID):\(line))")
        #endif
    }

    init(replaceAuthority: EditorReplaceAuthorityState) {
        self.replaceAuthority = replaceAuthority
        replaceAuthority.observeAdvances(from: self) { [weak self, weak replaceBatch] fileID, line in
            let gen = self?.replaceAuthority.generation ?? 0
            self?.traceReplaceBarAction(
                "authorityAdvance gen=\(gen) supersededPreparing=\(replaceBatch?.isPreparing ?? false)",
                fileID: fileID, line: line
            )
            if replaceBatch?.isPreparing == true { replaceBatch?.supersede() }
        }
    }

    deinit { replaceAllTask?.cancel() }
}

final class EditorReplaceBatchCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false, explicitCancel = false
    func cancel(explicit: Bool = false) {
        lock.withLock { explicitCancel = explicitCancel || explicit; cancelled = true }
    }

    var wasExplicitlyCancelled: Bool {
        lock.withLock { explicitCancel }
    }

    var isCancelled: Bool {
        lock.withLock { cancelled }
    }
}

enum EditorReplaceActivity: Equatable { case idle, applying, preparing(completed: Int, total: Int) }

@MainActor final class EditorReplaceBatchRuntime {
    private(set) var actionID: UInt64 = 0, replacementGeneration: UInt64 = 0, replacement = "", preparationTotal = 0
    private(set) var cancellation: EditorReplaceBatchCancellation?
    var preparationTask: Task<Result<EditorReplacePreparedBatch, EditorReplaceBatchPreparationFailure>, Never>?
    var preparationActionID: UInt64?, lastResult: EditorReplaceBatchCommandResult?
    var onChunkForTesting: (@Sendable (EditorReplacePreparationChunk) -> Void)?
    var onProgressForTesting: ((EditorReplacePreparationProgress) -> Void)?
    var willCommitForTesting, didBeginApplyingForTesting, onPresentationChange: (() -> Void)?
    var applyingFrameDidElapseForTesting: (@MainActor () async -> Void)?
    var isPreparing = false {
        didSet { if isPreparing != oldValue { onPresentationChange?() } }
    }

    var isApplying = false {
        didSet { if isApplying != oldValue { onPresentationChange?() } }
    }

    var progress: [EditorReplacePreparationProgress] = [] {
        didSet { onPresentationChange?() }
    }

    var lastPreparationRanOffMain = false, preparationMilliseconds = 0.0, commitMilliseconds = 0.0

    var activity: EditorReplaceActivity {
        if isApplying { return .applying }; guard isPreparing else { return .idle }
        return .preparing(completed: progress.last?.completedMatchCount ?? 0,
                          total: progress.last?.totalMatchCount ?? preparationTotal)
    }

    func setReplacement(_ value: String) -> Bool {
        guard !ExactSourceText.matches(replacement, value) else { return false }
        replacement = value; precondition(replacementGeneration < .max)
        replacementGeneration += 1; cancellation?.cancel(); return true
    }

    func begin(total: Int = 0) -> EditorReplaceBatchCancellation {
        supersede(); let token = EditorReplaceBatchCancellation()
        cancellation = token; preparationTotal = total; progress = []; isPreparing = true; return token
    }

    func beginApplying() {
        isPreparing = false; isApplying = true; didBeginApplyingForTesting?()
    }

    func supersede() {
        precondition(actionID < .max); actionID += 1; cancellation?.cancel(); isPreparing = false; isApplying = false
    }

    func finish(action: UInt64, result: EditorReplaceBatchCommandResult) {
        if preparationActionID == action {
            preparationTask = nil; preparationActionID = nil
            isPreparing = false; cancellation = nil; lastResult = result
        }
        guard actionID == action else { return }
        isApplying = false; isPreparing = false; cancellation = nil; lastResult = result
    }

    deinit { cancellation?.cancel(); preparationTask?.cancel() }
}

enum EditorFindAppliedSelectionPolicy {
    static func accepts(
        _ applied: EditorAppliedSelection, identity: EditorDocumentIdentity?, revision: Int, textUTF16Length: Int
    ) -> Bool {
        applied.isDocumentInstalled && applied.documentIdentity != nil && applied.documentIdentity == identity
            && applied.sourceRevision == revision && applied.range.fits(inUTF16Length: textUTF16Length)
    }
}

enum EditorFindResponderSupport {
    private static let ownedIDs: Set<String> = [
        EditorFindAccessibility.queryField, EditorFindAccessibility.replacementField,
        EditorFindAccessibility.replaceDisclosure, EditorFindAccessibility.replaceButton,
        EditorFindAccessibility.replaceAllButton, EditorFindAccessibility.replaceCancelButton,
    ]

    @MainActor static func keyWindowHasEditorOrFindField(override: (() -> NSWindow?)? = nil) -> Bool {
        (override != nil ? override?() : NSApp.keyWindow).map(windowHasEditorOrFindChrome) ?? false
    }

    @MainActor static func windowHasEditorOrFindChrome(_ window: NSWindow) -> Bool {
        if EditorSelectionProbe.hasEditorFocus(in: window) { return true }
        guard let first = window.firstResponder else { return false }
        let hit: (NSView) -> Bool = {
            $0.accessibilityIdentifier() == EditorAccessibility.textViewIdentifier
                || ownedIDs.contains($0.accessibilityIdentifier())
        }
        if let view = first as? NSView, hit(view) { return true }
        guard let tv = first as? NSTextView else { return false }
        if let doc = tv.enclosingScrollView?.documentView, hit(doc) { return true }
        if let sup = tv.superview, sequence(first: sup, next: \.superview).contains(where: hit) { return true }
        return (tv.delegate as? NSTextField).map { ownedIDs.contains($0.accessibilityIdentifier()) } ?? false
    }
}

@MainActor enum EditorFindCommandDelivery {
    private static var menu: AppState? {
        KeyWindowRouter.shared.menuTarget(defaultFacade: nil)
    }

    static func installHooks() {
        let target: (NSWindow?) -> AppState? = { $0.flatMap { KeyWindowRouter.shared.facade(for: $0) } ?? menu }
        EditorFindActionHooks.showFind = { target($0)?.showOrRefocusEditorFind() }
        EditorFindActionHooks.findNext = { target($0)?.editorFindNext() }
        EditorFindActionHooks.findPrevious = { target($0)?.editorFindPrevious() }
        EditorFindActionHooks.useSelectionForFind = { target($0)?.useSelectionForEditorFind() }
        EditorFindActionHooks.cancelFind = { target($0)?.closeEditorFindBarFromEditorEscape() ?? false }
    }

    @discardableResult static func performShowFind() -> Bool {
        perform(.show) { $0.showOrRefocusEditorFind() }
    }

    @discardableResult static func performFindNext() -> Bool {
        perform(.next) { $0.editorFindNext() }
    }

    @discardableResult static func performFindPrevious() -> Bool {
        perform(.previous) { $0.editorFindPrevious() }
    }

    @discardableResult static func performUseSelectionForFind() -> Bool {
        perform(.useSelection) { $0.useSelectionForEditorFind() }
    }

    @discardableResult static func performReplace() -> Bool {
        menu?.performEditorReplaceMenuCommand() != nil
    }

    @discardableResult static func performReplaceAll() -> Bool {
        menu?.performEditorReplaceAllMenuCommand() ?? false
    }

    @discardableResult static func performShowFindAndReplace() -> Bool {
        guard let app = menu, app.hasOpenDocument, app.isEditorFindCommandContextActive() else { return false }
        app.showOrRefocusEditorFindAndReplace(); return true
    }

    private static func perform(_ command: EditorFindCommand, fallback: (AppState) -> Void) -> Bool {
        if EditorFindCommandDispatcher.send(command) { return true }
        guard let app = menu, app.isEditorFindCommandContextActive() else { return false }
        fallback(app); return true
    }
}
