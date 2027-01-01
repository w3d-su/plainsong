import AppKit
import Foundation
import MarkdownCore
import PreviewKit
import WebKit
import WorkspaceKit

@MainActor
extension AppState {
    /// Enabled only while a file-backed `.md`/`.mdx` document is current; untitled documents
    /// refuse export, as Save Copy does (`docs/export-gates.md` owner decision 2).
    var canExportCurrentDocumentAsHTML: Bool {
        isExportHTMLFileBacked && !isExportPrintSheetActive && exportHTMLDocumentWindow != nil
    }

    private var isExportHTMLFileBacked: Bool {
        shownSession.fileURL.flatMap(FileKind.init(url:)) != nil
    }

    static let exportHTMLWindowRegistered = Notification.Name("plainsong-export-document-window-registered")
    static let exportHTMLWorkspaceWindowIdentifier = NSUserInterfaceItemIdentifier("plainsong-workspace-window")

    /// An installed test provider, including nil, is authoritative.
    var exportHTMLDocumentWindow: NSWindow? {
        if let provider = windowState.exportHTMLOperations.panelWindowProvider { return provider() }
        if let attached = KeyWindowRouter.shared.attachedWindow(for: self) {
            return attached === windowState.exportHTMLOperations.printHostWindow ? nil : attached
        }
        let window = Self.exportHTMLDocumentWindow(key: NSApp.keyWindow, main: NSApp.mainWindow)
        return window === windowState.exportHTMLOperations.printHostWindow ? nil : window
    }

    static func exportHTMLDocumentWindow(key: NSWindow?, main: NSWindow?) -> NSWindow? {
        if let key, key.identifier == exportHTMLWorkspaceWindowIdentifier { return key }
        if let main, main.identifier == exportHTMLWorkspaceWindowIdentifier { return main }
        return nil
    }

    /// Starts one Export as HTML… operation and supersedes any older one. Returns the operation
    /// task so hosted tests can await it; the menu command discards it.
    @discardableResult
    func exportCurrentDocumentAsHTML() -> Task<Void, Never>? {
        beginExport(.html)
    }

    /// Starts one export or print. HTML and PDF share the panel-first path; Print renders
    /// first and then shows the standard print panel.
    @discardableResult
    func beginExport(_ product: ExportCommandProduct) -> Task<Void, Never>? {
        // While the print sheet is up its window is busy: refuse without superseding.
        guard !isExportPrintSheetActive else { return nil }
        supersedeActiveExportHTMLOperation()
        let snapshot: ExportHTMLOperationSnapshot
        switch captureExportHTMLSnapshot(product: product) {
        case let .success(captured): snapshot = captured
        case let .failure(reason):
            presentExportHTMLResult(.stopped(reason))
            return nil
        }
        windowState.exportHTMLOperations.activeOperationID = snapshot.operationID
        windowState.exportHTMLOperations.contextStopReason = nil
        if let window = snapshot.window {
            windowState.exportHTMLOperations.windowCloseObserver = NotificationCenter.default
                .publisher(for: NSWindow.willCloseNotification, object: window)
                .sink { [weak self] _ in self?.noteExportHTMLContextChange(.documentChanged) }
        }
        windowState.exportHTMLStatus = .exporting(
            operationID: snapshot.operationID, fileName: snapshot.defaultFileName, product: product
        )
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            let result: ExportHTMLOperationResult
            do {
                let controller = try await PreviewController.makeHTMLExportController(
                    websiteDataStore: windowState.exportHTMLOperations.websiteDataStoreProvider?()
                )
                defer { controller.invalidate() }
                if let stop = exportHTMLStopReason(for: snapshot) {
                    result = .stopped(stop)
                } else {
                    configureExportHTMLOffscreenController(controller, for: snapshot)
                    result = await runExportHTMLOperation(snapshot, controller: controller)
                }
            } catch {
                result = .stopped(exportHTMLStopReason(for: snapshot)
                    ?? .renderFailed(reason: "network-policy: \(error.localizedDescription)"))
            }
            finishExportHTMLOperation(snapshot, result: result)
        }
        windowState.exportHTMLOperations.activeTask = task
        return task
    }

    func captureExportHTMLSnapshot(
        product: ExportCommandProduct = .html
    ) -> Result<ExportHTMLOperationSnapshot, ExportHTMLStopReason> {
        let session = shownSession
        guard isExportHTMLFileBacked else { return .failure(.untitledDocument) }
        guard let window = exportHTMLDocumentWindow else { return .failure(.documentChanged) }
        if let reason = exportHTMLOwnershipStopReason() { return .failure(reason) }
        guard !hasPendingEditorSource(for: session) else { return .failure(.pendingEditorSource) }
        windowState.exportHTMLOperations.lastOperationID += 1
        return .success(ExportHTMLOperationSnapshot(
            operationID: windowState.exportHTMLOperations.lastOperationID,
            session: session,
            stateURL: sessionStateURL(for: session),
            workspaceRootURL: workspaceRootURL,
            workspaceAccess: workspaceRootContext.workspaceAccess,
            // B1: paper is white and dark backgrounds are not printed, so Print always
            // renders light. PDF keeps the invocation theme (E8 frozen-theme semantics).
            theme: product == .print
                ? .light
                : ExportHTMLTheme.resolve(
                    preferences.previewTheme,
                    appearance: NSApplication.shared.effectiveAppearance
                ),
            lineBreaks: preferences.previewLineBreaks,
            product: product,
            window: window
        ))
    }

    /// E1 fence: `nil` only while this exact operation is still the active one and its
    /// document, revision, URL, and workspace authority are unchanged.
    func exportHTMLStopReason(for snapshot: ExportHTMLOperationSnapshot) -> ExportHTMLStopReason? {
        guard windowState.exportHTMLOperations.activeOperationID == snapshot.operationID else { return .superseded }
        guard !Task.isCancelled else { return .cancelled }
        if let reason = windowState.exportHTMLOperations.contextStopReason { return reason }
        if snapshot.requiresWindow, snapshot.window == nil { return .documentChanged }
        guard let session = snapshot.session,
              session === shownSession,
              session.version == snapshot.textChange.version,
              session.fileKind == snapshot.textChange.fileKind,
              exportHTMLURLsMatch(session.fileURL, snapshot.textChange.fileURL),
              exportHTMLURLsMatch(sessionStateURL(for: session), snapshot.stateURL),
              !hasPendingEditorSource(for: session)
        else { return .documentChanged }
        guard exportHTMLURLsMatch(workspaceRootURL, snapshot.workspaceRootURL),
              workspaceRootContext.workspaceAccess === snapshot.workspaceAccess
        else { return .workspaceChanged }
        return exportHTMLOwnershipStopReason()
    }

    /// Records the first switch even when the owner switches back before the next await fence.
    func noteExportHTMLContextChange(_ reason: ExportHTMLStopReason) {
        guard windowState.exportHTMLOperations.activeOperationID != nil else { return }
        windowState.exportHTMLOperations.contextStopReason = windowState.exportHTMLOperations.contextStopReason
            ?? reason
    }

    func supersedeActiveExportHTMLOperation() {
        windowState.exportHTMLOperations.activeOperationID = nil
        windowState.exportHTMLOperations.windowCloseObserver = nil
        windowState.exportHTMLOperations.activeTask?.cancel()
        windowState.exportHTMLOperations.activeTask = nil
        windowState.exportHTMLStatus = nil
        windowState.exportHTMLOperations.offscreenController?.invalidate()
        windowState.exportHTMLOperations.presentedPanel?.cancel(nil)
        dismissExportPrintSheet()
    }

    // swiftlint:disable:next cyclomatic_complexity
    private func runExportHTMLOperation(
        _ snapshot: ExportHTMLOperationSnapshot, controller: PreviewController
    ) async -> ExportHTMLOperationResult {
        if snapshot.product == .print { return await runExportPrint(snapshot, controller: controller) }
        let destinationURL = await chooseExportHTMLDestination(for: snapshot)
        if let stop = exportHTMLStopReason(for: snapshot) { return .stopped(stop) }
        guard let destinationURL else { return .stopped(.cancelled) }

        // D5: the identity the panel approved is observed immediately after it returns and
        // becomes the only identity a confirmed overwrite may replace.
        let kind: ExportArtifactKind = snapshot.product == .pdf ? .pdf : .html
        let disposition: ExportArtifactDisposition
        switch ExportArtifactWriter.inspectDestination(at: destinationURL, kind: kind) {
        case .newLeaf: disposition = .createNew
        case let .existingRegularFile(identity): disposition = .replaceConfirmed(identity)
        case let .refused(failure): return .stopped(.destinationRefused(failure))
        }
        if let pause = windowState.exportHTMLOperations.didInspectDestination { await pause() }
        if let stop = exportHTMLStopReason(for: snapshot) { return .stopped(stop) }

        let export: PreviewHTMLExportResult
        switch await renderStaticExportHTML(snapshot, controller: controller) {
        case let .success(rendered): export = rendered
        case let .failure(stop): return .stopped(stop)
        }
        if snapshot.product == .pdf {
            return await writeExportPDF(
                snapshot, controller: controller, destinationURL: destinationURL,
                disposition: disposition, export: export
            )
        }
        if let pause = windowState.exportHTMLOperations.didPrepareArtifact { await pause() }
        if let stop = exportHTMLStopReason(for: snapshot) { return .stopped(stop) }
        guard case let .ready(html, _, _) = export else {
            return .stopped(.renderFailed(reason: "missing-export-result"))
        }
        let request = ExportArtifactWriteRequest(
            destinationURL: destinationURL, kind: .html, disposition: disposition, bytes: Data(html.utf8)
        )
        let outcome: ExportArtifactWriteOutcome =
            if let injected = windowState.exportHTMLOperations.injectedWriteOutcome {
                injected
            } else {
                writeExportArtifact(request, exportSource: snapshot.session)
            }
        if case let .committed(commit) = outcome {
            return .exported(commit, omittedImageCount: export.omittedImageCount)
        }
        return .written(outcome)
    }

    /// Renders the snapshot on the dedicated controller, waits for that exact `renderComplete`,
    /// then runs the D2 barrier. Fences after each suspension; the last fence is the final one.
    func renderStaticExportHTML(
        _ snapshot: ExportHTMLOperationSnapshot, controller: PreviewController
    ) async -> Result<PreviewHTMLExportResult, ExportHTMLStopReason> {
        let render = await controller.renderForExport(snapshot.textChange)
        if let stop = exportHTMLStopReason(for: snapshot) { return .failure(stop) }
        let renderID: Int
        switch render {
        case let .completed(completedRenderID): renderID = completedRenderID
        case let .failed(reason, _): return .failure(.renderFailed(reason: reason))
        }
        let export = await controller.exportHTML(matchingRenderID: renderID)
        if let stop = exportHTMLStopReason(for: snapshot) { return .failure(stop) }
        switch export {
        case .ready: return .success(export)
        case let .failed(reason, _, _): return .failure(.renderFailed(reason: reason))
        }
    }

    private func configureExportHTMLOffscreenController(
        _ controller: PreviewController, for snapshot: ExportHTMLOperationSnapshot
    ) {
        controller.webView.frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        // D1: forced off before the first render, whatever the live-preview preference is.
        controller.setAllowsRemoteImages(false)
        controller.setTheme(snapshot.theme.rawValue)
        controller.setLineBreaks(snapshot.lineBreaks)
        controller.setWorkspaceAssetRoot(snapshot.workspaceRootURL)
        windowState.exportHTMLOperations.offscreenController = controller
    }

    private func chooseExportHTMLDestination(for snapshot: ExportHTMLOperationSnapshot) async -> URL? {
        let source = snapshot.textChange.text
        let sourceURL = snapshot.textChange.fileURL
        let pathExtension = snapshot.product.pathExtension
        let filenameTask = Task.detached(priority: .userInitiated) {
            ExportFileName.make(for: sourceURL, source: source, pathExtension: pathExtension)
        }
        let filename = await withTaskCancellationHandler { await filenameTask.value } onCancel: {
            filenameTask.cancel()
        }
        guard exportHTMLStopReason(for: snapshot) == nil else { return nil }
        windowState.exportHTMLStatus = .exporting(
            operationID: snapshot.operationID, fileName: filename, product: snapshot.product
        )
        windowState.exportHTMLOperations.panelOperationID = snapshot.operationID
        defer {
            if windowState.exportHTMLOperations.panelOperationID == snapshot.operationID {
                windowState.exportHTMLOperations.panelOperationID = nil
            }
        }
        let request = ExportHTMLDestinationRequest(
            defaultFileName: filename, directoryURL: snapshot.defaultDirectoryURL,
            allowedExtension: snapshot.product.pathExtension
        )
        if let chooser = windowState.exportHTMLOperations.destinationChooser { return await chooser(request) }
        return await presentExportHTMLSavePanel(request, window: snapshot.window)
    }

    private func finishExportHTMLOperation(
        _ snapshot: ExportHTMLOperationSnapshot, result: ExportHTMLOperationResult
    ) {
        if windowState.exportHTMLOperations.activeOperationID == snapshot.operationID {
            windowState.exportHTMLOperations.activeOperationID = nil
            windowState.exportHTMLOperations.activeTask = nil
            windowState.exportHTMLOperations.offscreenController = nil
            windowState.exportHTMLOperations.windowCloseObserver = nil
            presentExportHTMLResult(result, operationID: snapshot.operationID, product: snapshot.product)
        }
        windowState.exportHTMLOperations.didFinishOperation?(snapshot.operationID, result)
    }

    func presentExportHTMLResult(
        _ result: ExportHTMLOperationResult, operationID: UInt64 = 0, product: ExportCommandProduct = .html
    ) {
        windowState.exportHTMLStatus = ExportHTMLNoticeMapper.notice(
            for: result, operationID: operationID, product: product
        ).map { .notice($0) }
    }

    func cancelExportHTML() {
        windowState.exportHTMLOperations.activeTask?.cancel()
        windowState.exportHTMLOperations.presentedPanel?.cancel(nil)
        dismissExportPrintSheet()
        windowState.exportHTMLOperations.offscreenController?.invalidate()
        windowState.exportHTMLStatus = nil
    }

    /// The export sheet changing key windows must not act as Save. Timer/explicit/termination
    /// autosaves retain their existing behavior; only this export-induced focus flush is skipped.
    func flushAutosaveAfterWindowResignedKey() {
        if windowState.exportHTMLOperations.panelOperationID == nil { flushAutosaveIfNeeded() }
    }

    func dismissExportHTMLNotice() {
        if case .notice = windowState.exportHTMLStatus { windowState.exportHTMLStatus = nil }
    }
}
