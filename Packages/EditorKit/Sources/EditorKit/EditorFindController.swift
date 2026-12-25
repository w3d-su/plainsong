import Foundation
import MarkdownCore

struct EditorFindReplacementArm: Equatable {
    var publication: EditorFindDocumentBinding?
}

/// Debounced, revision-fenced in-document find controller.
@MainActor
public final class EditorFindController {
    public private(set) var session: EditorFindSession?
    public private(set) var pendingNavigationCommand: EditorNavigationCommand?
    public private(set) var documentBinding: EditorFindDocumentBinding
    public private(set) var query: TextSearchQuery?
    public private(set) var caretAnchorUTF16: Int = 0
    public private(set) var queryGeneration: UInt64 = 0
    public private(set) var lastMatchRanOffMain = false
    public private(set) var completedMatchCount = 0
    public private(set) var cancelledMatchCount = 0
    public private(set) var droppedStaleMatchCount = 0

    private(set) var editScheduleCount = 0
    private(set) var replacementEngineInvocationCount = 0
    private(set) var replacementScheduleCount = 0
    private(set) var lastScheduleReason: EditorFindScheduleReason?
    var armedReplacementPublication: EditorFindReplacementArm?
    var recordedReplacementPublicationCount = 0

    public var debounceNanoseconds: UInt64 = 150_000_000
    public var navigationIDProvider: (() -> UInt64)?
    public var onSessionDidChange: (() -> Void)?

    var forceMainActorMatchForTesting = false
    var testMatchHold: EditorFindMatchHold?

    private var navigationSequence: UInt64 = 0
    private let matchWorker = EditorFindMatchWorker()
    private var stepIntentState = EditorFindStepIntentState()

    public init(documentBinding: EditorFindDocumentBinding = .empty) {
        self.documentBinding = documentBinding
    }

    public func rebindDocument(_ binding: EditorFindDocumentBinding) {
        armedReplacementPublication = nil
        let identityChanged = binding.identity != documentBinding.identity
        documentBinding = binding
        if identityChanged {
            session = nil
            pendingNavigationCommand = nil
            stepIntentState.clear()
        }
        scheduleMatch(reason: .rebind)
    }

    public func documentTextDidChange(text: String, revision: UInt64) {
        guard revision != documentBinding.revision || !ExactSourceText.matches(text, documentBinding.text) else {
            return
        }
        if recordArmedReplacementPublication(text: text, revision: revision) { return }
        documentBinding = EditorFindDocumentBinding(identity: documentBinding.identity, text: text, revision: revision)
        scheduleMatch(reason: .edit)
    }

    public func clearForNoDocument() {
        armedReplacementPublication = nil
        cancelInFlightWork()
        documentBinding = .empty
        query = nil
        session = nil
        pendingNavigationCommand = nil
        stepIntentState.clear()
        onSessionDidChange?()
    }

    public func setQuery(_ query: TextSearchQuery?, emitsNavigation: Bool = true) {
        self.query = query
        caretAnchorUTF16 = max(0, caretAnchorUTF16)
        scheduleMatch(reason: emitsNavigation ? .query : .patternOnly)
    }

    public func setCaretAnchor(_ utf16: Int) { caretAnchorUTF16 = max(0, utf16) }

    public func findNext() { step(delta: 1) }
    public func findPrevious() { step(delta: -1) }

    public func activateCurrentMatch() {
        stepIntentState.clearCurrentActivation()
        emitNavigation(for: session?.currentMatch)
        onSessionDidChange?()
    }

    public func suspendNavigation() {
        pendingNavigationCommand = nil
        stepIntentState.clear()
        guard session != nil else {
            scheduleMatch(reason: .patternOnly)
            return
        }
        cancelInFlightWork()
        stepIntentState.clearCurrentActivation()
        onSessionDidChange?()
    }

    public func cancelInFlightWork() {
        if matchWorker.cancel() { cancelledMatchCount &+= 1 }
        queryGeneration &+= 1
    }

    private func step(delta: Int) {
        guard var current = session else {
            stepIntentState.record(delta, generation: queryGeneration, hasQuery: query != nil)
            return
        }
        if !stepIntentState.consumeCurrentActivation() {
            current = delta > 0 ? current.next() : current.previous()
        }
        session = current
        emitNavigation(for: current.currentMatch)
        onSessionDidChange?()
    }
}

// MARK: - Scheduling & Replacement Handoff

extension EditorFindController {
    func armReplacementPublication() { armedReplacementPublication = EditorFindReplacementArm() }

    func recordArmedReplacementPublication(text: String, revision: UInt64) -> Bool {
        guard armedReplacementPublication != nil else { return false }
        recordedReplacementPublicationCount &+= 1
        armedReplacementPublication?.publication = EditorFindDocumentBinding(
            identity: documentBinding.identity, text: text, revision: revision
        )
        return true
    }

    func admitReplacementPublication(plan: EditorReplaceOneMatchPlan, text: String, revision: UInt64) -> Bool {
        guard armedReplacementPublication != nil else { return false }
        armedReplacementPublication = nil
        startReplacementGeneration(work: .one(plan), text: text, revision: revision)
        return true
    }

    func admitBatchReplacementPublication(
        plan: MarkdownCore.EditorReplaceBatchPlan,
        text: String,
        revision: UInt64,
        preWriteCurrentMatch: TextSearchMatch?,
        preWriteCaretUTF16: Int,
        mappedAnchorUTF16: Int
    ) -> Bool {
        guard armedReplacementPublication != nil else { return false }
        armedReplacementPublication = nil
        startReplacementGeneration(
            work: .batch(plan, preWriteCurrentMatch, preWriteCaretUTF16, mappedAnchorUTF16),
            text: text, revision: revision
        )
        return true
    }

    func abandonReplacementPublication() {
        guard let arm = armedReplacementPublication else { return }
        armedReplacementPublication = nil
        if let publication = arm.publication {
            documentTextDidChange(text: publication.text, revision: publication.revision)
        }
    }

    func installUnchangedContinuation(_ continuation: EditorReplaceContinuation) {
        installContinuation(continuation, stepsRecordedFor: nil)
    }

    func startReplacementGeneration(work: EditorFindMatchWorker.Replacement, text: String, revision: UInt64) {
        lastScheduleReason = .replacement(resumeUTF16: work.resumeUTF16)
        replacementScheduleCount &+= 1
        documentBinding = EditorFindDocumentBinding(identity: documentBinding.identity, text: text, revision: revision)
        replacementEngineInvocationCount &+= 1
        let binding = documentBinding
        let generation = beginGeneration()
        startMatchWork(binding: binding, generation: generation) {
            work.continuation(postWriteSource: text)
        } apply: { controller, continuation in
            controller.installContinuation(continuation, stepsRecordedFor: generation)
        }
    }

    func installContinuation(_ continuation: EditorReplaceContinuation, stepsRecordedFor generation: UInt64?) {
        let resolved = stepIntentState.resolveContinuation(continuation.session, generation: generation)
        session = resolved
        caretAnchorUTF16 = continuation.resumeUTF16
        emitNavigation(to: resolved.currentMatch?.range ?? continuation.collapsedSelection)
        onSessionDidChange?()
    }

    private struct Work {
        let binding: EditorFindDocumentBinding
        let generation: UInt64
        let query: TextSearchQuery
        let caretAnchor: Int
        let preferredOrdinal: Int?
        let shouldNavigate: Bool
    }

    private func scheduleMatch(reason: EditorFindScheduleReason) {
        if case .replacement = reason {
            assertionFailure("Replacement publications use startReplacementGeneration")
            return
        }
        if reason == .edit { editScheduleCount &+= 1 }
        lastScheduleReason = reason
        let binding = documentBinding
        let currentQuery = query
        let anchor = caretAnchorUTF16
        let debounce = debounceNanoseconds
        let preferredOrdinal: Int? = reason == .edit ? session?.currentOrdinal : nil
        let shouldNavigate = reason.emitsNavigationOnCompletion
        let generation = beginGeneration()

        guard let currentQuery, !currentQuery.pattern.isEmpty else {
            session = currentQuery.map { EditorFindSession.empty(query: $0, caretAnchorUTF16: anchor) }
            pendingNavigationCommand = nil
            stepIntentState.clearPendingSteps()
            onSessionDidChange?()
            return
        }

        let work = Work(
            binding: binding, generation: generation, query: currentQuery,
            caretAnchor: anchor, preferredOrdinal: preferredOrdinal, shouldNavigate: shouldNavigate
        )
        matchWorker.schedule(owner: self, work: work, debounce: debounce) { controller, item in
            controller.startMatchWork(binding: item.binding, generation: item.generation) {
                EditorFindSession.search(
                    in: item.binding.text, query: item.query,
                    caretAnchorUTF16: item.caretAnchor, preferredOrdinal: item.preferredOrdinal
                )
            } apply: { owner, found in
                let resolution = owner.stepIntentState.resolve(
                    found, generation: item.generation, shouldNavigate: item.shouldNavigate
                )
                owner.session = resolution.session
                if resolution.emitsNavigation { owner.emitNavigation(for: resolution.session.currentMatch) }
                owner.onSessionDidChange?()
            }
        }
    }

    private func beginGeneration() -> UInt64 {
        cancelInFlightWork()
        queryGeneration &+= 1
        session = nil
        pendingNavigationCommand = nil
        stepIntentState.clear()
        onSessionDidChange?()
        return queryGeneration
    }

    private func startMatchWork<Output: Sendable>(
        binding: EditorFindDocumentBinding,
        generation: UInt64,
        compute: @escaping @Sendable () -> Output,
        apply: @escaping @MainActor (EditorFindController, Output) -> Void
    ) {
        matchWorker.start(
            owner: self,
            request: .init(
                binding: binding, generation: generation,
                hold: testMatchHold, forceMain: forceMainActorMatchForTesting
            ),
            compute: compute,
            current: { ($0.documentBinding, $0.queryGeneration) },
            apply: { controller, output, ranOffMain, isCurrent in
                controller.lastMatchRanOffMain = ranOffMain
                guard isCurrent else {
                    controller.droppedStaleMatchCount &+= 1
                    return
                }
                controller.completedMatchCount &+= 1
                apply(controller, output)
            }
        )
    }

    private func emitNavigation(for match: TextSearchMatch?) {
        if let match { emitNavigation(to: match.range) }
    }

    private func emitNavigation(to selection: NSRange) {
        guard let identity = documentBinding.identity else { return }
        let id = navigationIDProvider?() ?? { navigationSequence &+= 1; return navigationSequence }()
        pendingNavigationCommand = .navigate(EditorNavigationRequest(
            id: id, documentIdentity: identity, selection: selection, shouldFocusEditor: false
        ))
    }
}

// MARK: - Step Intent & Off-Main Worker

struct EditorFindStepIntentState {
    private struct PendingStepIntent: Equatable {
        let generation: UInt64
        let firstDirection: Int
        var netSteps: Int
    }

    private var shouldActivateCurrentOnNextStep = false
    private var pendingStepIntent: PendingStepIntent?

    mutating func clear() { shouldActivateCurrentOnNextStep = false; pendingStepIntent = nil }
    mutating func clearPendingSteps() { pendingStepIntent = nil }
    mutating func clearCurrentActivation() { shouldActivateCurrentOnNextStep = false }

    mutating func consumeCurrentActivation() -> Bool {
        guard shouldActivateCurrentOnNextStep else { return false }
        shouldActivateCurrentOnNextStep = false
        return true
    }

    mutating func resolve(
        _ session: EditorFindSession, generation: UInt64, shouldNavigate: Bool
    ) -> (session: EditorFindSession, emitsNavigation: Bool) {
        if let intent = pendingStepIntent, intent.generation == generation {
            clear()
            let steps = shouldNavigate ? intent.netSteps : intent.netSteps - intent.firstDirection
            return (steps == 0 ? session : session.stepped(by: steps), true)
        }
        shouldActivateCurrentOnNextStep = !shouldNavigate && session.currentMatch != nil
        return (session, shouldNavigate)
    }

    mutating func resolveContinuation(_ session: EditorFindSession, generation: UInt64?) -> EditorFindSession {
        var resolved = session
        if let generation, let intent = pendingStepIntent, intent.generation == generation {
            resolved = resolved.stepped(by: intent.netSteps)
        }
        clear()
        return resolved
    }

    mutating func record(_ delta: Int, generation: UInt64, hasQuery: Bool) {
        guard hasQuery else { return }
        let ceiling = EditorFindLimits.retainedMatchCeiling
        if var intent = pendingStepIntent, intent.generation == generation {
            intent.netSteps = min(ceiling, max(-ceiling, intent.netSteps &+ delta))
            pendingStepIntent = intent
        } else {
            pendingStepIntent = PendingStepIntent(generation: generation, firstDirection: delta, netSteps: delta)
        }
    }
}

@MainActor
final class EditorFindMatchWorker {
    enum Replacement: Sendable {
        case one(EditorReplaceOneMatchPlan)
        case batch(EditorReplaceBatchPlan, TextSearchMatch?, Int, Int)

        var resumeUTF16: Int {
            switch self {
            case let .one(plan): plan.resumeUTF16
            case let .batch(_, _, _, anchor): anchor
            }
        }

        nonisolated func continuation(postWriteSource: String) -> EditorReplaceContinuation {
            switch self {
            case let .one(plan):
                EditorReplaceContinuationPlanning.afterOneReplace(plan: plan, postWriteSource: postWriteSource)
            case let .batch(plan, match, caret, _):
                EditorReplaceContinuationPlanning.afterBatch(
                    plan: plan, preWriteCurrentMatch: match,
                    preWriteCaretUTF16: caret, postWriteSource: postWriteSource
                )
            }
        }
    }

    struct Request {
        let binding: EditorFindDocumentBinding
        let generation: UInt64
        let hold: EditorFindMatchHold?
        let forceMain: Bool
    }

    private struct Fence: Equatable {
        let documentIdentity: EditorDocumentIdentity?
        let sourceRevision: UInt64
        let queryGeneration: UInt64
    }

    private var matchTask: Task<Void, Never>?
    private var debounceTask: Task<Void, Never>?

    deinit {
        matchTask?.cancel()
        debounceTask?.cancel()
    }

    func cancel() -> Bool {
        let hadWork = debounceTask != nil || matchTask != nil
        debounceTask?.cancel(); debounceTask = nil
        matchTask?.cancel(); matchTask = nil
        return hadWork
    }

    func schedule<Owner: AnyObject, Work>(
        owner: Owner, work: Work, debounce: UInt64, run: @escaping @MainActor (Owner, Work) -> Void
    ) {
        debounceTask = Task { @MainActor [weak owner] in
            if debounce > 0 { try? await Task.sleep(nanoseconds: debounce) }
            guard !Task.isCancelled, let owner else { return }
            run(owner, work)
        }
    }

    func start<Owner: AnyObject, Output: Sendable>(
        owner: Owner,
        request: Request,
        compute: @escaping @Sendable () -> Output,
        current: @escaping @MainActor (Owner) -> (EditorFindDocumentBinding, UInt64),
        apply: @escaping @MainActor (Owner, Output, Bool, Bool) -> Void
    ) {
        let fence = Fence(
            documentIdentity: request.binding.identity,
            sourceRevision: request.binding.revision,
            queryGeneration: request.generation
        )
        let hold = request.hold
        let forceMain = request.forceMain
        matchTask?.cancel()
        matchTask = Task { @MainActor [weak owner] in
            let result: (output: Output, ranOffMain: Bool)
            if forceMain {
                if let hold { await hold.waitIfHeld() }
                result = (compute(), pthread_main_np() == 0)
            } else {
                result = await Task.detached(priority: .userInitiated) {
                    if let hold { await hold.waitIfHeld() }
                    return (compute(), pthread_main_np() == 0)
                }.value
            }
            guard let owner else { return }
            let (binding, generation) = current(owner)
            let currentFence = Fence(
                documentIdentity: binding.identity, sourceRevision: binding.revision, queryGeneration: generation
            )
            apply(owner, result.output, result.ranOffMain, currentFence == fence)
        }
    }
}
