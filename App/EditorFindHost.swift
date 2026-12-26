import AppKit
import EditorKit
import Foundation
import MarkdownCore

// MARK: - Find & Replace Accessibility, UI State, Focus & Marked-Text Owners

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

enum EditorFindChromeFocus: Hashable { case matchCase, wholeWord, previous, next, done }

struct EditorFindUIState: Equatable {
    var isBarVisible = false
    var queryText = ""
    var matchCase = false
    var wholeWord = false
    var focusRequestID: UInt64 = 0
    var focusAppliedID: UInt64 = 0
    var selectAllRequestID: UInt64 = 0
    var selectAllAppliedID: UInt64 = 0
    var focusSupersededID: UInt64 = 0
    var matchCounterText = ""
    var isTruncated = false
    var hasActiveQuery = false
    var isReplaceExpanded = false
    var replacementText = ""
    var replacementValidity: EditorReplaceValueValidity = .valid

    func isLiterallyIdentical(to other: EditorFindUIState) -> Bool {
        self == other
            && ExactSourceText.matches(queryText, other.queryText)
            && ExactSourceText.matches(replacementText, other.replacementText)
            && ExactSourceText.matches(matchCounterText, other.matchCounterText)
    }

    var isReplaceRowActive: Bool {
        isBarVisible && isReplaceExpanded
    }

    mutating func requestFocusAndSelectAll() {
        focusRequestID &+= 1; selectAllRequestID &+= 1
    }

    mutating func requestFocusOnly() {
        focusRequestID &+= 1
    }

    mutating func supersedePendingFocus() {
        if focusRequestID > focusSupersededID { focusSupersededID = focusRequestID }
    }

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
        guard let session else { matchCounterText = ""; isTruncated = false; hasActiveQuery = false; return }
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
        matchCounterText = ""; isTruncated = false
    }

    mutating func closeBar() {
        isBarVisible = false; supersedePendingFocus()
    }

    func makeSearchQuery() -> TextSearchQuery {
        TextSearchQuery(pattern: queryText, caseSensitivity: matchCase ? .sensitive : .smart, wholeWord: wholeWord)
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

struct EditorFindCachedSelection: Equatable {
    let documentIdentity: EditorDocumentIdentity?
    let sourceRevision: Int
    let range: NSRange
}

@MainActor
final class EditorFindHost {
    let controller = EditorFindController()
    let replaceAuthority: EditorReplaceAuthorityState
    let replaceBatch = EditorReplaceBatchRuntime()
    let replaceMarkedTextOwners = EditorReplaceMarkedTextOwners()
    var ui = EditorFindUIState()
    var matchHighlightRequest: EditorFindMatchHighlightRequest?
    var presentationTask: Task<Void, Never>?
    var lastPublishedFindNavigationID: UInt64?
    var latestKnownEditorSelection: EditorFindCachedSelection?
    var didInstallSessionObserver = false
    var chromeFocusByWindow: [Int: EditorFindChromeFocus] = [:]
    var commandContextOverride: Bool?
    var keyWindowNumberOverride: Int?
    var keyWindowOverride: (() -> NSWindow?)?
    var replaceStatus: EditorReplaceStatus?
    var replaceStatusSerial: UInt64 = 0
    var replaceAllTask: Task<Void, Never>?
    var lastReplaceAnnouncement: String?
    var didInstallReplacePresentation = false
    var didAnnounceReplacePreparation = false
    var isBlockedStatusCheckPending = false
    var isReplacePresentationPublishPending = false

    #if DEBUG
        private(set) var replaceBarTrace: [String] = []
        var lastTracedRowModelSignature: String?
    #endif

    func traceReplaceBarAction(
        _ message: @autoclosure () -> String, fileID: StaticString = #fileID, line: UInt = #line
    ) {
        #if DEBUG
            if replaceBarTrace.count >= 64 { replaceBarTrace.removeFirst(replaceBarTrace.count - 63) }
            let ms = Int(ProcessInfo.processInfo.systemUptime * 1000)
            replaceBarTrace.append("+\(ms)ms \(message()) (\(fileID):\(line))")
        #endif
    }

    nonisolated func traceReplaceBarActionOffMain(_ message: @autoclosure () -> String) {
        #if DEBUG
            let msg = message()
            Task { @MainActor in traceReplaceBarAction(msg) }
        #endif
    }

    init(replaceAuthority: EditorReplaceAuthorityState) {
        self.replaceAuthority = replaceAuthority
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

    deinit { presentationTask?.cancel(); replaceAllTask?.cancel() }
}

final class EditorReplaceBatchCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var explicitCancel = false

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

enum EditorReplaceActivity: Equatable {
    case idle, applying
    case preparing(completed: Int, total: Int)
}

@MainActor
final class EditorReplaceBatchRuntime {
    private(set) var actionID: UInt64 = 0
    private(set) var replacementGeneration: UInt64 = 0
    private(set) var replacement = ""
    private(set) var cancellation: EditorReplaceBatchCancellation?
    var preparationTask: Task<Result<EditorReplacePreparedBatch, EditorReplaceBatchPreparationFailure>, Never>?
    var preparationActionID: UInt64?
    var onChunkForTesting: (@Sendable (EditorReplacePreparationChunk) -> Void)?
    var onProgressForTesting: ((EditorReplacePreparationProgress) -> Void)?
    var willCommitForTesting: (() -> Void)?
    var didBeginApplyingForTesting: (() -> Void)?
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

    private(set) var preparationTotal = 0
    var onPresentationChange: (() -> Void)?
    var lastPreparationRanOffMain = false
    var preparationMilliseconds = 0.0
    var commitMilliseconds = 0.0
    var lastResult: EditorReplaceBatchCommandResult?

    func cancel() {
        cancellation?.cancel(explicit: true); supersede()
    }

    func setReplacement(_ value: String) -> Bool {
        guard !ExactSourceText.matches(replacement, value) else { return false }
        replacement = value
        precondition(replacementGeneration < .max)
        replacementGeneration += 1
        cancellation?.cancel()
        return true
    }

    func begin(total: Int = 0) -> EditorReplaceBatchCancellation {
        supersede()
        let token = EditorReplaceBatchCancellation()
        cancellation = token; preparationTotal = total; progress = []; isPreparing = true
        return token
    }

    func beginApplying() {
        isPreparing = false; isApplying = true; didBeginApplyingForTesting?()
    }

    func supersedeIfPreparing() {
        guard isPreparing else { return }; supersede()
    }

    var activity: EditorReplaceActivity {
        if isApplying { return .applying }
        guard isPreparing else { return .idle }
        let latest = progress.last
        return .preparing(
            completed: latest?.completedMatchCount ?? 0,
            total: latest?.totalMatchCount ?? preparationTotal
        )
    }

    func supersede() {
        precondition(actionID < .max)
        actionID += 1; cancellation?.cancel(); isPreparing = false; isApplying = false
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
