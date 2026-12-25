import AppKit
import MarkdownCore
import STTextView

/// Retains the model of the last applied attribute pass for WYSIWYG Replace proof.
@MainActor
struct EditorReplacePresentationSnapshot {
    let styledText: HighlightedText
    let installation: EditorDocumentBindingInstallation?
    let sourceRevision: Int?

    init(styledText: HighlightedText, coordinator: MarkdownTextViewCoordinator?) {
        self.styledText = styledText
        installation = coordinator?.currentDocumentBindingInstallation
        sourceRevision = coordinator?.currentInstalledSourceSnapshot?.revision
    }
}

// MARK: - WYSIWYG Replace Proof & Batch Presentation Suspension

@MainActor
extension MarkdownTextViewCoordinator {
    func isReplaceRangeRevealed(_ match: NSRange, in textView: STTextView) -> Bool {
        guard let view = textView as? MarkdownSTTextView,
              view.wysiwygZeroWidthContentStorageDelegate != nil
        else { return true }
        guard let installed = view.replacePresentationSnapshot,
              installed.installation == currentDocumentBindingInstallation,
              installed.sourceRevision == currentInstalledSourceSnapshot?.revision,
              let plan = installed.styledText.foldPlan,
              let storage = MarkdownTextView.textStorage(of: view),
              containsRange(installed.styledText.range, match),
              containsRange(NSRange(location: 0, length: storage.length), installed.styledText.range)
        else { return false }

        let rawSlice = (storage.string as NSString).substring(with: installed.styledText.range)
        guard ExactSourceText.matches(rawSlice, installed.styledText.sourceString) else { return false }

        var foldProofRanges = [match]
        for region in plan.regions where NSIntersectionRange(region.sourceRange, match).length > 0
            && WYSIWYGInlineFoldPresentation.includes(region.kind, linkFoldingEnabled: plan.linkFoldingEnabled)
        {
            guard region.isRevealed, containsRange(installed.styledText.range, region.sourceRange) else { return false }
            for range in region.foldRanges where range.length > 0 {
                guard containsRange(region.sourceRange, range) else { return false }
                foldProofRanges.append(range)
            }
        }
        var imageProofRanges = [match]
        for image in plan.imageRegions where NSIntersectionRange(image.sourceRange, match).length > 0 {
            guard containsRange(installed.styledText.range, image.sourceRange) else { return false }
            imageProofRanges.append(image.sourceRange)
        }
        let hasFold = foldProofRanges.contains { range in
            storage.containsAttribute(in: range) { WYSIWYGInlineFoldPresentation.containsFoldedDelimiterAttributes($0) }
        }
        let hasImage = imageProofRanges.contains { range in
            storage.containsAttribute(in: range) { $0[WYSIWYGImagePresentationMarker.attribute] != nil }
        }
        let hasTable = storage.containsAttribute(in: match) { $0[WYSIWYGTableRowPresentationMarker.attribute] != nil }
        return !hasFold && !hasImage && !hasTable
    }

    func revealReplaceImageAfterNavigation(_ match: NSRange, in textView: STTextView) {
        guard textView.selectedRange() == match,
              let view = textView as? MarkdownSTTextView,
              let storage = MarkdownTextView.textStorage(of: view),
              containsRange(NSRange(location: 0, length: storage.length), match)
        else { return }
        var locations: Set<Int> = []
        storage.enumerateAttribute(WYSIWYGImagePresentationMarker.attribute, in: match) { value, _, _ in
            if let marker = value as? WYSIWYGImagePresentationMarker { locations.insert(marker.sourceRange.location) }
        }
        for location in locations {
            view.revealWYSIWYGImagePresentationIfNeeded(at: location)
        }
    }

    /// Suspends WYSIWYG projection attributes over the paragraph-expanded enclosing batch slice.
    func suspendBatchReplacePresentation(in textView: STTextView, enclosing: NSRange? = nil) -> Bool {
        guard let view = textView as? MarkdownSTTextView,
              view.wysiwygZeroWidthContentStorageDelegate != nil,
              let storage = MarkdownTextView.textStorage(of: view)
        else { return false }
        let manager = view.undoManager
        let restoresRegistration = manager?.isUndoRegistrationEnabled == true
        if restoresRegistration { manager?.disableUndoRegistration() }
        let targetRange: NSRange = if let enclosing {
            (storage.string as NSString).paragraphRange(for: enclosing.clamped(toLength: storage.length))
        } else {
            NSRange(location: 0, length: storage.length)
        }
        storage.beginEditing()
        storage.removeAttribute(WYSIWYGInlineFoldPresentation.foldedDelimiterAttribute, range: targetRange)
        storage.removeAttribute(WYSIWYGImagePresentationMarker.attribute, range: targetRange)
        storage.removeAttribute(WYSIWYGTableRowPresentationMarker.attribute, range: targetRange)
        storage.endEditing()
        if restoresRegistration { manager?.enableUndoRegistration() }
        view.replacePresentationSnapshot = nil
        imageThumbnailPresentationController.presentationWasReset(in: view)
        if let textRange = NSTextRange(targetRange, in: view.textContentManager) {
            view.textLayoutManager.invalidateLayout(for: textRange)
        }
        view.needsDisplay = true
        return true
    }

    func restoreFailedBatchPresentation(in textView: STTextView, previousResetRevision: Int?) {
        guard minimumReconciledHighlightRevision == previousResetRevision,
              let view = textView as? MarkdownSTTextView
        else { return }
        lastAppliedHighlightFoldPlan = nil
        view.replacePresentationSnapshot = nil
        imageThumbnailPresentationController.presentationWasReset(in: view)
        minimumReconciledHighlightRevision = invalidateReconciledPresentation?() ?? scheduleDirectHighlight(in: view)
    }

    private func containsRange(_ outer: NSRange, _ inner: NSRange) -> Bool {
        outer.location != NSNotFound && inner.location != NSNotFound
            && outer.location >= 0 && inner.location >= outer.location
            && inner.length > 0 && outer.length >= inner.length
            && inner.location - outer.location <= outer.length - inner.length
    }
}

private extension NSAttributedString {
    func containsAttribute(in range: NSRange, where predicate: ([NSAttributedString.Key: Any]) -> Bool) -> Bool {
        var found = false
        enumerateAttributes(in: range) { attributes, _, stop in
            if predicate(attributes) { found = true; stop.pointee = true }
        }
        return found
    }
}

// MARK: - Cycle-Free Selection Undo & Rejected-Write Undo Guard

/// Restores selection after native Undo/Redo finishes, using thread-safe `NotificationToken`
/// and clamping restored selections to the live storage length.
@MainActor
final class EditorReplaceBatchSelectionUndo {
    private weak var textView: STTextView?

    init(textView: STTextView) {
        self.textView = textView
    }

    func register(priorSelection: NSRange, postSelection: NSRange) {
        textView?.undoManager?.registerUndo(withTarget: self) { [self] _ in
            MainActor.assumeIsolated {
                self.restoreAfterNativeGroup(priorSelection, inverse: postSelection)
            }
        }
    }

    private func restoreAfterNativeGroup(_ selection: NSRange, inverse: NSRange) {
        guard let view = textView, let manager = view.undoManager else { return }
        let notification = manager.isUndoing
            ? Notification.Name.NSUndoManagerDidUndoChange
            : Notification.Name.NSUndoManagerDidRedoChange
        let token = NotificationToken()
        token.set(NotificationCenter.default.addObserver(
            forName: notification, object: manager, queue: nil
        ) { [weak view, token] _ in
            token.cancel()
            MainActor.assumeIsolated {
                guard let view else { return }
                let length = MarkdownTextView.textStorage(of: view)?.length ?? 0
                view.textSelection = selection.clamped(toLength: length)
            }
        })
        manager.registerUndo(withTarget: self) { [self] _ in
            MainActor.assumeIsolated {
                self.restoreAfterNativeGroup(inverse, inverse: selection)
            }
        }
    }
}

/// Suppresses native undo group registration when a Replace write was rejected and restored.
@MainActor
final class EditorReplaceRejectedWriteUndo {
    private weak var textView: STTextView?
    private weak var coordinator: MarkdownTextViewCoordinator?
    private let preWriteSource: String
    private let preWriteRevision: Int
    private let onAppliedChange: () -> Void
    private var observer: NotificationToken?
    private(set) var didSuppressUndoRegistration = false

    init(
        textView: STTextView,
        coordinator: MarkdownTextViewCoordinator,
        preWriteSource: String,
        preWriteRevision: Int,
        onAppliedChange: @escaping () -> Void = {}
    ) {
        self.textView = textView
        self.coordinator = coordinator
        self.preWriteSource = preWriteSource
        self.preWriteRevision = preWriteRevision
        self.onAppliedChange = onAppliedChange
    }

    func guarding(_ write: () -> Void) {
        observer = NotificationToken(NotificationCenter.default.addObserver(
            forName: STTextView.textDidChangeNotification, object: textView, queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.textDidChange() }
        })
        defer { finish() }
        write()
    }

    private func textDidChange() {
        defer {
            if !didSuppressUndoRegistration,
               let snapshot = coordinator?.currentInstalledSourceSnapshot,
               snapshot.revision > preWriteRevision
            {
                onAppliedChange()
            }
        }
        guard !didSuppressUndoRegistration,
              let textView, let coordinator,
              let undoManager = textView.undoManager,
              undoManager.isUndoRegistrationEnabled,
              let snapshot = coordinator.currentInstalledSourceSnapshot,
              snapshot.revision == preWriteRevision,
              ExactSourceText.matches(snapshot.source, preWriteSource)
        else { return }
        let nativeMatches = MarkdownTextView.textStorage(of: textView) != nil
            ? MarkdownTextView.plainTextMatches(textView, preWriteSource)
            : ExactSourceText.matches(textView.text ?? "", preWriteSource)
        guard nativeMatches else { return }
        undoManager.disableUndoRegistration()
        didSuppressUndoRegistration = true
    }

    private func finish() {
        observer = nil
        if didSuppressUndoRegistration { textView?.undoManager?.enableUndoRegistration() }
    }
}

// MARK: - Replace Batch Spike Compatibility (`AppTests/EditorReplaceBatchSpikeAppTests`)

enum EditorReplaceBatchMechanism: String {
    case reverseOrderedNativeEdits, minimalEnclosingRange, fullDocument
}

struct EditorReplaceBatchRequest {
    let ranges: [NSRange]
    let replacement: String
    let isAuthorized: Bool
    let postSelection: NSRange?

    init(ranges: [NSRange], replacement: String, isAuthorized: Bool = true, postSelection: NSRange? = nil) {
        self.ranges = ranges
        self.replacement = replacement
        self.isAuthorized = isAuthorized
        self.postSelection = postSelection
    }
}

struct EditorReplaceBatchResult: Equatable {
    let applied: Bool
    let mechanism: EditorReplaceBatchMechanism
    let nativeEditCount: Int
}

enum EditorReplaceBatchSpikePlan: Equatable {
    case reverseOrderedNativeEdits
    case minimalEnclosingRange(range: NSRange, text: String)
    case fullDocument(text: String)
}

enum EditorReplaceBatchSpike {
    static func plan(
        source: String, ranges: [NSRange], replacement: String, mechanism: EditorReplaceBatchMechanism
    ) -> EditorReplaceBatchSpikePlan? {
        guard !ranges.isEmpty,
              let enclosing = EditorReplaceSourceConstruction.enclosingRange(of: ranges),
              let slice = EditorReplaceSourceConstruction.replacedSlice(
                  source, enclosing: enclosing, ranges: ranges, replacement: replacement
              )
        else { return nil }
        switch mechanism {
        case .reverseOrderedNativeEdits: return .reverseOrderedNativeEdits
        case .minimalEnclosingRange: return .minimalEnclosingRange(range: enclosing, text: slice)
        case .fullDocument:
            return EditorReplaceSourceConstruction.replacedSource(
                source, ranges: ranges, replacement: replacement
            ).map(EditorReplaceBatchSpikePlan.fullDocument)
        }
    }
}

@MainActor
extension MarkdownTextViewCoordinator {
    @discardableResult
    func performReplaceBatchSpike(
        _ request: EditorReplaceBatchRequest,
        using mechanism: EditorReplaceBatchMechanism,
        in textView: STTextView
    ) -> EditorReplaceBatchResult {
        let source = MarkdownTextView.textStorage(of: textView)?.string ?? textView.text ?? ""
        guard request.isAuthorized,
              let plan = EditorReplaceBatchSpike.plan(
                  source: source, ranges: request.ranges, replacement: request.replacement, mechanism: mechanism
              )
        else { return EditorReplaceBatchResult(applied: false, mechanism: mechanism, nativeEditCount: 0) }
        var editCount = 0
        let applied = performPreflightedTextMutation(in: textView) {
            textView.breakUndoCoalescing()
            let manager = textView.undoManager
            manager?.beginUndoGrouping()
            defer { manager?.endUndoGrouping() }
            let priorSelection = textView.selectedRange()
            manager?.registerUndo(withTarget: textView) { view in
                MainActor.assumeIsolated { view.textSelection = priorSelection }
            }
            editingBehaviorGuard.isApplying = true
            switch plan {
            case .reverseOrderedNativeEdits:
                for range in request.ranges.reversed() {
                    textView.insertText(request.replacement, replacementRange: range)
                    editCount += 1
                }
            case let .minimalEnclosingRange(range, text):
                textView.insertText(text, replacementRange: range); editCount += 1
            case let .fullDocument(text):
                textView.insertText(text, replacementRange: NSRange(location: 0, length: (source as NSString).length))
                editCount += 1
            }
            editingBehaviorGuard.isApplying = false
            if let post = request.postSelection {
                textView.textSelection = post
                EditorReplaceBatchSelectionUndo(textView: textView).register(
                    priorSelection: priorSelection, postSelection: post
                )
            }
        }
        return EditorReplaceBatchResult(
            applied: applied && editCount > 0,
            mechanism: mechanism,
            nativeEditCount: editCount
        )
    }
}
