import Foundation
import MarkdownCore

/// Immutable document binding observed by in-document find.
public struct EditorFindDocumentBinding: Equatable, Sendable {
    public let identity: EditorDocumentIdentity?, text: String, revision: UInt64
    public init(identity: EditorDocumentIdentity?, text: String, revision: UInt64) {
        self.identity = identity
        self.text = text
        self.revision = revision
    }

    public static let empty = EditorFindDocumentBinding(identity: nil, text: "", revision: 0)
}

/// Why a match was scheduled — decides whether completion emits navigation.
///
/// Product rules (docs/editor-find-gates.md §5.1):
/// - `.query` → navigate to the match resolved from the caret anchor
/// - `.edit` / `.rebind` → recompute session/counter only; do **not** move selection
enum EditorFindScheduleReason: Equatable { case query, patternOnly, edit, rebind, replacement(resumeUTF16: Int) }

/// Debounced, revision-fenced in-document find controller.
@MainActor
public final class EditorFindController {
    struct Arm: Equatable { var publication: EditorFindDocumentBinding? }
    private struct PendingStep: Equatable {
        let generation: UInt64, firstDirection: Int
        var netSteps: Int
    }

    private struct Fence: Equatable { let id: EditorDocumentIdentity?, rev, gen: UInt64 }

    struct BatchReplacementAdmission {
        let plan: MarkdownCore.EditorReplaceBatchPlan, text: String, revision: UInt64
        let preWriteCurrentMatch: TextSearchMatch?, preWriteCaretUTF16, mappedAnchorUTF16: Int
    }

    public private(set) var session: EditorFindSession?, pendingNavigationCommand: EditorNavigationCommand?
    public private(set) var documentBinding: EditorFindDocumentBinding, query: TextSearchQuery?
    public private(set) var caretAnchorUTF16 = 0, queryGeneration: UInt64 = 0, lastMatchRanOffMain = false
    public private(set) var completedMatchCount = 0, cancelledMatchCount = 0, droppedStaleMatchCount = 0
    /// Searches that stopped before their end because a newer one replaced them.
    private(set) var interruptedMatchCount = 0
    /// Ordinary `.edit` schedules. A replacement revision must not increment this.
    private(set) var editScheduleCount = 0, replacementEngineInvocationCount = 0, replacementScheduleCount = 0
    private(set) var lastScheduleReason: EditorFindScheduleReason?
    var armedReplacementPublication: Arm?, recordedReplacementPublicationCount = 0

    /// Debounce before match admission. Tests may set to 0.
    public var debounceNanoseconds: UInt64 = 150_000_000
    public var navigationIDProvider: (() -> UInt64)?, onSessionDidChange: (() -> Void)?
    var forceMainActorMatchForTesting = false, testMatchHold: EditorFindMatchHold?

    private var navigationSequence: UInt64 = 0, activateCurrentOnNextStep = false, pendingStep: PendingStep?
    private var matchTask, debounceTask: Task<Void, Never>?

    public init(documentBinding: EditorFindDocumentBinding = .empty) {
        self.documentBinding = documentBinding
    }

    deinit {
        matchTask?.cancel()
        debounceTask?.cancel()
    }

    /// Rebinds to a new document: cancel, clear, re-run. Does **not** auto-navigate.
    public func rebindDocument(_ binding: EditorFindDocumentBinding) {
        armedReplacementPublication = nil
        let changed = binding.identity != documentBinding.identity
        documentBinding = binding
        if changed {
            session = nil
            pendingNavigationCommand = nil
            activateCurrentOnNextStep = false
            pendingStep = nil
        }
        scheduleMatch(reason: .rebind)
    }

    /// Source publication: an ordinary `.edit` recomputes matches/counter and does
    /// **not** move the selection.
    ///
    /// While a Replace's own native write is in progress, the publication is
    /// only recorded. The executor then admits it as one `.replacement` rescan that
    /// navigates to the continuation, or hands it back here as an ordinary edit.
    public func documentTextDidChange(text: String, revision: UInt64) {
        guard revision != documentBinding.revision || !ExactSourceText.matches(text, documentBinding.text)
        else { return }
        let next = EditorFindDocumentBinding(identity: documentBinding.identity, text: text, revision: revision)
        if armedReplacementPublication != nil {
            recordedReplacementPublicationCount &+= 1
            armedReplacementPublication?.publication = next
            return
        }
        documentBinding = next
        scheduleMatch(reason: .edit)
    }

    /// No document remains: cancel and clear session **and** query (F4b controller half).
    /// Leaving `query` set would re-run a background match on the next document bind.
    public func clearForNoDocument() {
        armedReplacementPublication = nil
        cancelInFlightWork()
        documentBinding = .empty
        query = nil
        session = nil
        pendingNavigationCommand = nil
        activateCurrentOnNextStep = false
        pendingStep = nil
        onSessionDidChange?()
    }

    public func setQuery(_ query: TextSearchQuery?, emitsNavigation: Bool = true) {
        // An option toggle and a reopened bar run the pattern Find already has, so no more keys follow.
        let isKnownPattern = emitsNavigation && query?.pattern == self.query?.pattern
        self.query = query
        caretAnchorUTF16 = max(0, caretAnchorUTF16)
        scheduleMatch(reason: emitsNavigation ? .query : .patternOnly, isKnownPattern: isKnownPattern)
    }

    public func setCaretAnchor(_ utf16: Int) {
        caretAnchorUTF16 = max(0, utf16)
    }

    public func findNext() {
        step(delta: 1)
    }

    public func findPrevious() {
        step(delta: -1)
    }

    /// Re-activates the current match with a fresh navigation ID (F3).
    public func activateCurrentMatch() {
        activateCurrentOnNextStep = false
        if let match = session?.currentMatch { emitNavigation(to: match.range) }
        onSessionDidChange?()
    }

    /// Retains the resolved ordinal; `cancelInFlightWork` advances the generation so a detached
    /// result drops at apply. With no session yet the query is still debouncing: fencing it would
    /// leave it permanently unusable, so it reruns counter-only. Otherwise ⌘G continues from it.
    public func suspendNavigation() {
        pendingNavigationCommand = nil
        activateCurrentOnNextStep = false
        pendingStep = nil
        guard session != nil else {
            scheduleMatch(reason: .patternOnly)
            return
        }
        cancelInFlightWork()
        onSessionDidChange?()
    }

    public func cancelInFlightWork() {
        if debounceTask != nil || matchTask != nil { cancelledMatchCount &+= 1 }
        debounceTask?.cancel()
        debounceTask = nil
        matchTask?.cancel()
        matchTask = nil
        queryGeneration &+= 1
    }

    private func step(delta: Int) {
        guard var cur = session else {
            guard query != nil else { return }
            let lim = EditorFindLimits.retainedMatchCeiling
            if var step = pendingStep, step.generation == queryGeneration {
                step.netSteps = min(lim, max(-lim, step.netSteps &+ delta))
                pendingStep = step
            } else { pendingStep = .init(generation: queryGeneration, firstDirection: delta, netSteps: delta) }
            return
        }
        if activateCurrentOnNextStep {
            activateCurrentOnNextStep = false
        } else {
            cur = delta > 0 ? cur.next() : cur.previous()
        }
        session = cur
        if let match = cur.currentMatch { emitNavigation(to: match.range) }
        onSessionDidChange?()
    }

    /// The executor verified that `text` at `revision` is exactly the planned post-write
    /// source. That revision is consumed once, by one `afterOneReplace` rescan; a recorded
    /// publication of the same write is superseded by it and never becomes an `.edit`.
    ///
    /// Returns `false` without effect when the arm did not survive the write: a rebind or
    /// `clearForNoDocument` during it already moved Find to newer document state.
    func admitReplacementPublication(plan: EditorReplaceOneMatchPlan, text: String, revision: UInt64) -> Bool {
        guard armedReplacementPublication != nil else { return false }
        armedReplacementPublication = nil
        runReplacement(resumeUTF16: plan.resumeUTF16, text: text, revision: revision) {
            EditorReplaceContinuationPlanning.afterOneReplace(plan: plan, postWriteSource: text)
        }
        return true
    }

    func admitBatchReplacementPublication(_ adm: BatchReplacementAdmission) -> Bool {
        guard armedReplacementPublication != nil else { return false }
        armedReplacementPublication = nil
        runReplacement(resumeUTF16: adm.mappedAnchorUTF16, text: adm.text, revision: adm.revision) {
            EditorReplaceContinuationPlanning.afterBatch(
                plan: adm.plan, preWriteCurrentMatch: adm.preWriteCurrentMatch,
                preWriteCaretUTF16: adm.preWriteCaretUTF16, postWriteSource: adm.text
            )
        }
        return true
    }

    /// The write did not produce the planned source. A publication recorded during it is
    /// handed back as an ordinary edit (counter-only, no navigation).
    func abandonReplacementPublication() {
        guard let arm = armedReplacementPublication else { return }
        armedReplacementPublication = nil
        if let pub = arm.publication { documentTextDidChange(text: pub.text, revision: pub.revision) }
    }

    /// Installs a Replace continuation and emits its non-focus-stealing navigation: the new
    /// current match, or the collapsed selection at `resumeUTF16` when none follows.
    ///
    /// ⌘G / ⇧⌘G pressed while `generation` was computing apply on top of the continuation,
    /// each as one step past it (a navigating result, like `.query`). Pass `nil` when no
    /// generation was in flight (literal-identical advance).
    func installContinuation(_ cont: EditorReplaceContinuation, generation: UInt64? = nil) {
        var resolved = cont.session
        if let gen = generation, let step = pendingStep, step.generation == gen {
            resolved = resolved.stepped(by: step.netSteps)
        }
        activateCurrentOnNextStep = false
        pendingStep = nil
        session = resolved
        caretAnchorUTF16 = cont.resumeUTF16
        emitNavigation(to: resolved.currentMatch?.range ?? cont.collapsedSelection)
        onSessionDidChange?()
    }

    private func runReplacement(
        resumeUTF16: Int, text: String, revision: UInt64,
        compute: @escaping @Sendable () -> EditorReplaceContinuation
    ) {
        lastScheduleReason = .replacement(resumeUTF16: resumeUTF16)
        replacementScheduleCount &+= 1
        replacementEngineInvocationCount &+= 1
        documentBinding = .init(identity: documentBinding.identity, text: text, revision: revision)
        // Beginning a generation calls the session observer, which may rebind.
        let binding = documentBinding, gen = beginGeneration()
        startMatchWork(binding: binding, generation: gen, compute: compute) { owner, cont in
            owner.installContinuation(cont, generation: gen)
        }
    }

    private func scheduleMatch(reason: EditorFindScheduleReason, isKnownPattern: Bool = false) {
        if reason == .edit { editScheduleCount &+= 1 }
        lastScheduleReason = reason
        let binding = documentBinding, curQuery = query, anchor = caretAnchorUTF16
        let debounce = isKnownPattern ? 0 : debounceNanoseconds
        let preferred: Int? = reason == .edit ? session?.currentOrdinal : nil
        let shouldNav = reason == .query, gen = beginGeneration()
        guard let curQuery, !curQuery.pattern.isEmpty else {
            session = curQuery.map { .empty(query: $0, caretAnchorUTF16: anchor) }
            pendingNavigationCommand = nil
            pendingStep = nil
            onSessionDidChange?()
            return
        }
        debounceTask = Task { @MainActor [weak self] in
            if debounce > 0 { try? await Task.sleep(nanoseconds: debounce) }
            guard !Task.isCancelled, let self else { return }
            startMatchWork(binding: binding, generation: gen) {
                EditorFindSession.search(
                    in: binding.text, query: curQuery, caretAnchorUTF16: anchor, preferredOrdinal: preferred,
                    isCancelled: { Task.isCancelled }
                )
            } apply: { owner, found in
                let resolved: EditorFindSession, emitsNav: Bool
                if let step = owner.pendingStep, step.generation == gen {
                    owner.activateCurrentOnNextStep = false
                    owner.pendingStep = nil
                    let delta = shouldNav ? step.netSteps : step.netSteps - step.firstDirection
                    resolved = delta == 0 ? found : found.stepped(by: delta)
                    emitsNav = true
                } else {
                    owner.activateCurrentOnNextStep = !shouldNav && found.currentMatch != nil
                    resolved = found
                    emitsNav = shouldNav
                }
                owner.session = resolved
                if emitsNav, let match = resolved.currentMatch { owner.emitNavigation(to: match.range) }
                owner.onSessionDidChange?()
            }
        }
    }

    /// Fences work and clears results and steps before notifying observers. New presses
    /// record against the returned generation, never superseded query or revision ranges.
    private func beginGeneration() -> UInt64 {
        cancelInFlightWork()
        queryGeneration &+= 1
        session = nil
        pendingNavigationCommand = nil
        activateCurrentOnNextStep = false
        pendingStep = nil
        onSessionDidChange?()
        return queryGeneration
    }

    /// Runs `compute` off the main actor. A current result updates the counters and applies
    /// here; a superseded one only increments the stale-drop counter.
    private func startMatchWork<Output: Sendable>(
        binding: EditorFindDocumentBinding, generation: UInt64,
        compute: @escaping @Sendable () -> Output?, apply: @escaping @MainActor (EditorFindController, Output) -> Void
    ) {
        let fence = Fence(id: binding.identity, rev: binding.revision, gen: generation)
        let hold = testMatchHold, forceMain = forceMainActorMatchForTesting
        matchTask?.cancel()
        matchTask = Task { @MainActor [weak self] in
            let res: (Output?, Bool) = if forceMain {
                await {
                    if let hold { await hold.waitIfHeld() }
                    return (compute(), pthread_main_np() == 0)
                }()
            } else {
                await {
                    let search = Task.detached(priority: .userInitiated) {
                        if let hold { await hold.waitIfHeld() }
                        return (compute(), pthread_main_np() == 0)
                    }
                    // A detached task does not notice that this one was cancelled.
                    return await withTaskCancellationHandler { await search.value } onCancel: { search.cancel() }
                }()
            }
            guard let self else { return }
            lastMatchRanOffMain = res.1
            if res.0 == nil { interruptedMatchCount &+= 1 }
            guard Fence(id: documentBinding.identity, rev: documentBinding.revision, gen: queryGeneration) == fence,
                  let output = res.0
            else {
                droppedStaleMatchCount &+= 1
                return
            }
            completedMatchCount &+= 1
            apply(self, output)
        }
    }

    private func emitNavigation(to selection: NSRange) {
        guard let identity = documentBinding.identity else { return }
        let id = navigationIDProvider?() ?? {
            navigationSequence &+= 1
            return navigationSequence
        }()
        pendingNavigationCommand = .navigate(EditorNavigationRequest(
            id: id, documentIdentity: identity, selection: selection, shouldFocusEditor: false
        ))
    }
}
