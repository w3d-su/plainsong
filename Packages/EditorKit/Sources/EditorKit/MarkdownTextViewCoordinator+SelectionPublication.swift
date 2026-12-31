import Foundation

@MainActor
extension MarkdownTextViewCoordinator {
    var isInsideRepresentableUpdate: Bool {
        representableUpdateDepth > 0
    }

    func beginRepresentableUpdate() {
        representableUpdateDepth += 1
    }

    func endRepresentableUpdate() {
        precondition(representableUpdateDepth > 0)
        representableUpdateDepth -= 1
    }

    func invalidateDeferredSelectionPublication() {
        installedDocument.latestSelection = nil
    }

    /// A navigation applied from `updateNSView` must publish its SwiftUI selection binding
    /// on the next main turn. The native selection is already exact, and further updates of the
    /// same document keep it. A newer user selection is published at once and replaces it, and
    /// another document drops it.
    func publishAppliedSelection(_ range: NSRange) {
        publishSelection(range)
    }

    func publishObservedSelection(_ range: NSRange) {
        publishSelection(range)
    }

    private func publishSelection(_ range: NSRange) {
        guard isInsideRepresentableUpdate else {
            selection = range
            return
        }

        let publicationIdentity = currentDocumentIdentity
        let publicationBindingID = installedDocument.installedBindingID
        let publicationSource = installedDocument.text
        let publicationEpoch = selectionPublicationEpoch
        installedDocument.latestSelection = range
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  selectionPublicationEpoch == publicationEpoch,
                  currentDocumentIdentity == publicationIdentity,
                  installedDocument.installedBindingID == publicationBindingID,
                  publicationBindingID != nil || installedDocument.text == publicationSource,
                  let latest = installedDocument.latestSelection,
                  latest != selection
            else { return }
            selection = latest
        }
    }
}
