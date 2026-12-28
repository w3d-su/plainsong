import Foundation
import MarkdownCore

extension PreviewController {
    public func installAssetReader(_ reader: any PreviewAssetReading) {
        assetSchemeHandler.installReader(reader)
    }

    public func observe(_ session: DocumentSession, debounceNanoseconds: UInt64 = 150_000_000) async {
        var pendingTask: Task<Void, Never>?
        defer { pendingTask?.cancel() }
        for await change in session.textChanges() {
            pendingTask?.cancel()
            pendingTask = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: debounceNanoseconds) } catch { return }
                guard !Task.isCancelled else { return }
                self?.render(change, for: session)
            }
        }
    }

    public func render(_ change: DocumentTextChange, for session: DocumentSession? = nil) {
        if let session, isAlreadySubmitted(change, session: session) { return }
        _ = submitRender(change, session: session)
    }

    @discardableResult
    func renderForTesting(_ change: DocumentTextChange) -> Int {
        submitRender(change)
    }

    func submitRender(_ change: DocumentTextChange, session: DocumentSession? = nil) -> Int {
        guard !isInvalidated else { return -1 }
        let context = cachedAssetContext(fileURL: change.fileURL)
        let rootID = assetSchemeHandler.updateAllowedRoot(context.allowedRoot)
        exportAssetAccess = nil
        return prepareRender(change, session: session, identity: nil, assetContext: context, assetRootID: rootID)
    }

    func prepareIOSRender(
        _ snapshot: DocumentSnapshot,
        identity: IOSDocumentIdentity,
        assetAccess: PreviewAssetAccessContext?
    ) {
        guard !isInvalidated else { return }
        setPresentedDocumentIdentifier(identity.rawValue.uuidString)
        let install = assetSchemeHandler.updateAuthority(assetAccess)
        if install.reportsMissingDirectoryGrant { emitPreviewEvent(.failed(.unavailable)) }
        let change = DocumentTextChange(
            text: snapshot.text, version: snapshot.version, fileKind: snapshot.fileKind, fileURL: snapshot.fileURL
        )
        exportAssetAccess = assetAccess
        _ = prepareRender(
            change, session: nil, identity: identity,
            assetContext: Self.grantedAssetContext(fileURL: snapshot.fileURL, access: assetAccess),
            assetRootID: install.token
        )
    }

    func prepareRender(
        _ change: DocumentTextChange,
        session: DocumentSession?,
        identity: IOSDocumentIdentity?,
        assetContext: PreviewAssetContext,
        assetRootID: String
    ) -> Int {
        guard !isInvalidated else { return -1 }
        recoverRemoteImageNetworkPolicyIfNeeded()
        exportSourceText = change.text
        exportAssetRootURL = assetContext.allowedRoot
        failPendingExportWork(reason: "render-superseded")
        let renderID = nextAllocatedRenderID()
        checkboxSession = session
        checkboxRenderID = renderID
        checkboxVersion = change.version
        iosDocumentIdentity = identity
        lastSubmittedRender = session.map { renderSubmission(change, session: $0, renderID: renderID) }
        scrollDeliveryState.registerRender(
            renderID,
            documentIdentifier: presentedDocumentIdentifier ?? change.fileURL?.standardizedFileURL.absoluteString
        )
        enqueueRender(PreviewRenderRequest(
            change: change, renderID: renderID, baseDir: assetContext.baseDir, assetRootID: assetRootID
        ))
        return renderID
    }
}
