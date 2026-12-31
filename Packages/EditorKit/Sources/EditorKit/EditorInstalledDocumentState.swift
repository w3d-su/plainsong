import SwiftUI

@MainActor
struct EditorInstalledDocumentState {
    private var textBinding: Binding<String>
    private var selectionBinding: Binding<NSRange?>
    /// The latest selection that the editor has published for the installed document, or will publish on
    /// the next main turn. SwiftUI can give an update an older one from `selectionBinding`, even a few
    /// milliseconds after a write. Only the editor writes this binding, so its latest selection counts.
    var latestSelection: NSRange?
    /// Selections published by a document that left the editor before its binding write ran.
    /// Keeping these by binding ID lets a same-turn switch restore a jump when that document returns.
    private var carriedSelections: [EditorDocumentBindingID: NSRange] = [:]
    private var documentBinding: EditorDocumentBindingRegistration?
    private var sourceSnapshot: EditorDocumentSourceSnapshot?
    private(set) var identity: EditorDocumentIdentity?
    private(set) var isInstalled = false
    private var nextCandidateGeneration: UInt64 = 0
    private(set) var preparedCandidateGeneration: UInt64?
    private(set) var installedCandidateGeneration: UInt64?

    init(text: Binding<String>, selection: Binding<NSRange?>) {
        textBinding = text
        selectionBinding = selection
    }

    var text: String {
        get { textBinding.wrappedValue }
        set { textBinding.wrappedValue = newValue }
    }

    var selection: NSRange? {
        get { selectionBinding.wrappedValue }
        set {
            latestSelection = newValue
            selectionBinding.wrappedValue = newValue
        }
    }

    var isPreparedCandidateInstalled: Bool {
        isInstalled && preparedCandidateGeneration == installedCandidateGeneration
    }

    var installedSourceSnapshot: EditorDocumentSourceSnapshot? {
        sourceSnapshot
    }

    /// App's source now, which SwiftUI may not have delivered to the view yet.
    var currentAppSnapshot: EditorDocumentSourceSnapshot? {
        documentBinding?.sourceContract?.snapshot()
    }

    var hasSourceContract: Bool {
        documentBinding?.sourceContract != nil
    }

    /// App model binding the installed candidate carries (Replace installation proof).
    var installedBindingID: EditorDocumentBindingID? {
        documentBinding?.id
    }

    mutating func prepare(
        text: Binding<String>,
        selection: Binding<NSRange?>,
        documentIdentity: EditorDocumentIdentity?,
        documentBinding: EditorDocumentBindingRegistration?,
        navigationCommand: EditorNavigationCommand?
    ) -> EditorDocumentTransitionCandidate {
        nextCandidateGeneration += 1
        preparedCandidateGeneration = nextCandidateGeneration

        // Before the first installation there is no live document to protect. Once
        // installed, bindings change only in `install`, after exact text validation.
        if !isInstalled {
            textBinding = text
            selectionBinding = selection
        }

        let preparedSourceSnapshot = documentBinding?.sourceContract?.snapshot()
        let preparedSource = preparedSourceSnapshot?.source ?? text.wrappedValue
        let publishedSelection: NSRange? = if let bindingID = documentBinding?.id {
            if isSameSelectionOwner(documentBinding, identity: documentIdentity) {
                latestSelection
            } else if let carriedSelection = carriedSelections[bindingID] {
                carriedSelection
            } else if let latestSelection, selection.wrappedValue == latestSelection {
                // SwiftUI can still expose the previous document's selection during a same-turn
                // switch. A new binding with that exact value has no carried selection yet, so it
                // starts at the editor's default caret instead of replacing its first word.
                NSRange(location: 0, length: 0)
            } else {
                selection.wrappedValue
            }
        } else {
            // A document without a binding ID has no stable owner token. Its public binding is the
            // only reliable selection source, so a replacement must not inherit the previous view's
            // deferred selection.
            if documentIdentity != nil, documentIdentity == identity {
                latestSelection ?? selection.wrappedValue
            } else {
                selection.wrappedValue
            }
        }

        return EditorDocumentTransitionCandidate(
            generation: nextCandidateGeneration,
            sourceText: preparedSource,
            sourceSnapshot: preparedSourceSnapshot,
            requestedSelection: publishedSelection ?? selection.wrappedValue,
            navigationCommand: navigationCommand,
            text: text,
            selection: selection,
            documentIdentity: documentIdentity,
            documentBinding: documentBinding
        )
    }

    mutating func install(
        _ candidate: EditorDocumentTransitionCandidate
    ) -> (EditorDocumentInstallation, EditorDocumentBindingTransition) {
        let previousBinding = documentBinding
        let bindingChanged = previousBinding?.id != candidate.documentBinding?.id
        let restoredSelection: NSRange? = if let binding = candidate.documentBinding {
            carriedSelections[binding.id]
        } else {
            nil
        }
        if bindingChanged, let previousID = previousBinding?.id {
            if let latestSelection {
                carriedSelections[previousID] = latestSelection
            } else {
                carriedSelections.removeValue(forKey: previousID)
            }
        }
        if bindingChanged {
            latestSelection = restoredSelection
            if let bindingID = candidate.documentBinding?.id {
                carriedSelections.removeValue(forKey: bindingID)
            }
        }
        textBinding = candidate.text
        selectionBinding = candidate.selection
        identity = candidate.documentIdentity
        documentBinding = candidate.documentBinding
        sourceSnapshot = candidate.sourceSnapshot
        isInstalled = true
        installedCandidateGeneration = candidate.generation
        return (
            EditorDocumentInstallation(generation: candidate.generation),
            EditorDocumentBindingTransition(
                revoked: bindingChanged ? previousBinding : nil,
                installed: bindingChanged ? candidate.documentBinding : nil
            )
        )
    }

    /// A nil binding ID is one shared selection owner, as the public editor contract specifies.
    private func isSameSelectionOwner(
        _ binding: EditorDocumentBindingRegistration?,
        identity: EditorDocumentIdentity?
    ) -> Bool {
        binding?.id == documentBinding?.id && identity == self.identity
    }

    mutating func revokeDocumentBinding() -> EditorDocumentBindingRegistration? {
        defer {
            documentBinding = nil
            sourceSnapshot = nil
        }
        return documentBinding
    }

    func requestWriterActivation(
        installationID: EditorDocumentBindingInstallationID
    ) -> EditorDocumentWriterEventResult? {
        guard let documentBinding,
              let sourceContract = documentBinding.sourceContract,
              let sourceSnapshot
        else {
            return nil
        }
        return sourceContract.writer(.activate(
            EditorDocumentBindingInstallation(
                bindingID: documentBinding.id,
                installationID: installationID
            ),
            from: sourceSnapshot
        ))
    }

    func publishSource(
        _ source: String,
        installationID: EditorDocumentBindingInstallationID
    ) -> EditorDocumentSourcePublicationResult? {
        guard let documentBinding,
              let sourceContract = documentBinding.sourceContract,
              let sourceSnapshot
        else {
            return nil
        }
        return sourceContract.publish(EditorDocumentSourcePublication(
            installation: EditorDocumentBindingInstallation(
                bindingID: documentBinding.id,
                installationID: installationID
            ),
            base: sourceSnapshot,
            source: source
        ))
    }

    mutating func acceptSourceSnapshot(_ snapshot: EditorDocumentSourceSnapshot) {
        sourceSnapshot = snapshot
        textBinding.wrappedValue = snapshot.source
    }

    mutating func synchronizeSourceSnapshot(_ snapshot: EditorDocumentSourceSnapshot) {
        sourceSnapshot = snapshot
    }

    mutating func refreshSourceSnapshot() {
        guard let snapshot = currentAppSnapshot else { return }
        sourceSnapshot = snapshot
    }

    func isSourceRevisionCurrent() -> Bool {
        guard let sourceSnapshot,
              let currentSnapshot = currentAppSnapshot
        else {
            return true
        }
        return sourceSnapshot.revision == currentSnapshot.revision
    }

    func canProveCurrentSource(
        for candidate: EditorDocumentTransitionCandidate
    ) -> Bool {
        guard isInstalled,
              documentBinding?.id == candidate.documentBinding?.id,
              let sourceSnapshot,
              let candidateSnapshot = candidate.sourceSnapshot
        else {
            return false
        }
        return sourceSnapshot.revision == candidateSnapshot.revision
    }

    func reportPendingSource(
        _ event: (EditorDocumentBindingInstallation) -> EditorDocumentPendingSourceEvent,
        installationID: EditorDocumentBindingInstallationID
    ) {
        guard let documentBinding,
              let sourceContract = documentBinding.sourceContract
        else {
            return
        }
        sourceContract.pendingSource(event(EditorDocumentBindingInstallation(
            bindingID: documentBinding.id,
            installationID: installationID
        )))
    }

    func releaseWriter(installationID: EditorDocumentBindingInstallationID) {
        guard let documentBinding,
              let sourceContract = documentBinding.sourceContract
        else {
            return
        }
        _ = sourceContract.writer(.release(EditorDocumentBindingInstallation(
            bindingID: documentBinding.id,
            installationID: installationID
        )))
    }

    func recordFullSourceComparison(_ kind: EditorDocumentSourceFullComparisonKind) {
        documentBinding?.sourceContract?.recordFullSourceComparison(kind)
    }
}
