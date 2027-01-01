import AppKit
import Foundation
import MarkdownCore
import PDFKit
import PreviewKit
import UniformTypeIdentifiers
import WorkspaceKit

/// PDF export, Print…, destination ownership, and app-private staging root.
@MainActor
extension AppState {
    @discardableResult
    func exportCurrentDocumentAsPDF() -> Task<Void, Never>? {
        beginExport(.pdf)
    }

    @discardableResult
    func printCurrentDocument() -> Task<Void, Never>? {
        beginExport(.print)
    }

    /// While the print sheet is up the document window is busy hosting it: File ›
    /// Export…/Print… stay ineligible and `beginExport` refuses without superseding.
    var isExportPrintSheetActive: Bool {
        windowState.exportHTMLOperations.printHostWindow != nil
            || windowState.exportHTMLOperations.printCompletions.values.contains { !$0.isResolved }
    }

    func dismissExportPrintSheet() {
        if let window = windowState.exportHTMLOperations.printHostWindow, let sheet = window.attachedSheet {
            window.endSheet(sheet, returnCode: .cancel)
        }
        setExportPrintHostWindow(nil)
        for completion in windowState.exportHTMLOperations.printCompletions.values where !completion.isResolved {
            completion.resolve(false)
        }
    }

    /// Setting the host window changes export eligibility, so post the notification the
    /// menu snapshot listens for.
    private func setExportPrintHostWindow(_ window: NSWindow?) {
        guard windowState.exportHTMLOperations.printHostWindow !== window else { return }
        windowState.exportHTMLOperations.printHostWindow = window
        NotificationCenter.default.post(name: AppState.exportHTMLWindowRegistered, object: window)
    }

    // swiftlint:disable:next cyclomatic_complexity
    func runExportPrint(
        _ snapshot: ExportHTMLOperationSnapshot, controller: PreviewController
    ) async -> ExportHTMLOperationResult {
        let rendered: PreviewHTMLExportResult
        switch await renderStaticExportHTML(snapshot, controller: controller) {
        case let .success(export): rendered = export
        case let .failure(stop): return .stopped(stop)
        }
        guard case .ready = rendered else { return .stopped(.renderFailed(reason: "missing-export-result")) }
        if let stop = exportHTMLStopReason(for: snapshot) { return .stopped(stop) }
        guard let printInfo = exportPrintInfo() else { return .stopped(.renderFailed(reason: "print-info")) }
        let document: ExportPDFDocument
        do { document = try await controller.captureExportPDF(pageAspect: exportPrintPageAspect(printInfo)) } catch {
            return exportPDFCaptureFailure(
                error,
                for: snapshot
            )
        }
        if let pause = windowState.exportHTMLOperations.didPrepareArtifact { await pause() }
        if let stop = exportHTMLStopReason(for: snapshot) { return .stopped(stop) }
        // PDFDocument is not Sendable, so parsing stays on main; the parse is lazy and
        // runs once per Print, not per keystroke.
        guard let pdfDocument = PDFDocument(data: document.data) else {
            return .stopped(.renderFailed(reason: "print-document"))
        }
        guard let window = snapshot.window else { return .stopped(.documentChanged) }
        windowState.exportHTMLOperations.printDocumentObserver?(pdfDocument)
        guard let operation = pdfDocument.printOperation(
            for: printInfo, scalingMode: .pageScaleToFit, autoRotate: false
        ) else { return .stopped(.renderFailed(reason: "print-operation")) }
        let suppress = windowState.exportHTMLOperations.printPanelSuppressedForTesting
        operation.showsPrintPanel = !suppress
        operation.showsProgressPanel = !suppress
        windowState.exportHTMLOperations.panelOperationID = snapshot.operationID
        defer {
            if windowState.exportHTMLOperations.panelOperationID == snapshot.operationID {
                windowState.exportHTMLOperations.panelOperationID = nil
            }
        }
        if await runExportPrintPanel(operation, window: window) {
            // A completed panel run persists only the page setup the user chose — paper
            // name and size, orientation, printer — for the next Print…; the job
            // disposition, saving URL, page range and copies must not leak into a later
            // print of another document, so the rest comes from a fresh shared copy.
            let persisted = (NSPrintInfo.shared.copy() as? NSPrintInfo) ?? NSPrintInfo()
            let chosen = operation.printInfo
            // Order matters: setting the printer first and the orientation last keeps
            // each write inside what the previous fields permit (paper sizes are
            // per-printer, and orientation rotates paperSize).
            persisted.printer = chosen.printer
            persisted.paperName = chosen.paperName
            persisted.paperSize = chosen.paperSize
            persisted.orientation = chosen.orientation
            windowState.exportHTMLOperations.lastPrintInfo = persisted
            return .printed
        }
        return .stopped(exportHTMLStopReason(for: snapshot) ?? .cancelled)
    }

    /// A copy of the panel's last chosen print info — or the test seam's — with the
    /// imageable area the planner's page aspect comes from.
    private func exportPrintInfo() -> NSPrintInfo? {
        if let provider = windowState.exportHTMLOperations.printInfoProvider { return provider() }
        if let last = windowState.exportHTMLOperations.lastPrintInfo { return last.copy() as? NSPrintInfo }
        return NSPrintInfo.shared.copy() as? NSPrintInfo
    }

    /// Imageable height / width. `imageablePageBounds` is already orientation-aware
    /// (landscape A4 reports 783 × 559), so the ratio is used as-is.
    private func exportPrintPageAspect(_ printInfo: NSPrintInfo) -> CGFloat {
        let bounds = printInfo.imageablePageBounds
        return (bounds.width > 0 && bounds.height > 0) ? (bounds.height / bounds.width) : 1
    }

    /// Typed mapping for PDF capture errors: supersede/cancel first (silent), then each
    /// `ExportPDFCaptureError` case.
    func exportPDFCaptureFailure(
        _ error: Error, for snapshot: ExportHTMLOperationSnapshot
    ) -> ExportHTMLOperationResult {
        if let stop = exportHTMLStopReason(for: snapshot) { return .stopped(stop) }
        if error is CancellationError { return .stopped(.cancelled) }
        if let captureError = error as? ExportPDFCaptureError { return .stopped(.captureFailed(captureError)) }
        return .stopped(.renderFailed(reason: "pdf-capture: \(error.localizedDescription)"))
    }

    func writeExportPDF(
        _ snapshot: ExportHTMLOperationSnapshot, controller: PreviewController,
        destinationURL: URL, disposition: ExportArtifactDisposition, export: PreviewHTMLExportResult
    ) async -> ExportHTMLOperationResult {
        let document: ExportPDFDocument
        do { document = try await controller.captureExportPDF() } catch { return exportPDFCaptureFailure(
            error,
            for: snapshot
        ) }
        if let pause = windowState.exportHTMLOperations.didPrepareArtifact { await pause() }
        if let stop = exportHTMLStopReason(for: snapshot) { return .stopped(stop) }
        guard !document.data.isEmpty else { return .stopped(.captureFailed(.emptyDocument)) }
        let request = ExportArtifactWriteRequest(
            destinationURL: destinationURL, kind: .pdf, disposition: disposition, bytes: document.data
        )
        let outcome: ExportArtifactWriteOutcome =
            if let injected = windowState.exportHTMLOperations.injectedWriteOutcome {
                injected
            } else {
                writeExportArtifact(request, exportSource: snapshot.session)
            }
        if case let .committed(commit) = outcome {
            return .exported(commit, omittedImageCount: export.omittedImageCount, shrunkPages: document.shrunkPages)
        }
        return .written(outcome)
    }

    /// A fresh panel per operation. Its URL is used once and never bookmarked or reused.
    func presentExportHTMLSavePanel(
        _ request: ExportHTMLDestinationRequest, window: NSWindow?
    ) async -> URL? {
        let panel = NSSavePanel()
        panel.title = request.allowedExtension == "pdf" ? "Export as PDF" : "Export as HTML"
        panel.prompt = "Export"
        panel.allowedContentTypes = UTType(filenameExtension: request.allowedExtension).map { [$0] } ?? []
        panel.nameFieldStringValue = request.defaultFileName
        panel.directoryURL = request.directoryURL
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.setAccessibilityLabel(request.accessibilityLabel)
        windowState.exportHTMLOperations.presentedPanel = panel
        defer {
            if windowState.exportHTMLOperations
                .presentedPanel === panel { windowState.exportHTMLOperations.presentedPanel = nil }
        }
        guard let window else { return nil }
        if let presenter = windowState.exportHTMLOperations.savePanelPresenter { return await presenter(panel, window) }
        return await withCheckedContinuation { continuation in
            panel.beginSheetModal(for: window) { response in
                continuation.resume(returning: response == .OK ? panel.url : nil)
            }
        }
    }

    func exportHTMLOwnershipStopReason() -> ExportHTMLStopReason? {
        if hasWorkspaceMutationRecoveryLoadFailure { return .recoveryStoresUnavailable }
        for session in workspaceSaveCopyOwnershipCandidates() {
            let id = ObjectIdentifier(session)
            if anchoredSessionFileBinding(for: session) == nil,
               registry.table[session: id].indeterminateWriteContext == nil
            {
                switch registry.table[session: id].unanchoredOwnershipProof {
                case .proven, .untitled: break
                case .unavailable, .none: return .unprovenDocumentOwnership
                }
            }
        }
        return nil
    }

    func exportHTMLURLsMatch(_ lhs: URL?, _ rhs: URL?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): true
        case let (left?, right?): exactFileURLSpellingMatches(left, right)
        default: false
        }
    }

    /// Answers the writer's synchronous ownership query for one inspected destination.
    ///
    /// An export never overwrites or shadows any owned identity, including the exported
    /// document's own file. The export source is exempt only when it owns no file at all
    /// (an untitled session), which is the one case where Save Copy's source exception
    /// cannot hide an owned identity.
    func exportArtifactDestinationOwnership(
        for inspection: ExportArtifactLeafInspection, exportSource: DocumentSession?
    ) -> ExportArtifactOwnershipDecision {
        do {
            try validateExportArtifactDestinationOwnership(inspection, exportSource: exportSource)
            return .permitted
        } catch { return .refused }
    }

    /// Export entry point over the recovery fence and both authoritative inventories.
    func validateExportArtifactDestinationOwnership(
        _ inspection: ExportArtifactLeafInspection, exportSource: DocumentSession?
    ) throws {
        let leafURL = inspection.canonicalLeafURL
        try validateWorkspaceMutationRecoveryStoresLoaded(at: leafURL)
        // The App's own leaf-path inspection must agree with the writer's; any identity, type,
        // spelling, parent, or case-policy change between the two fails closed.
        guard case let .success(appInspection) = ExportArtifactWriter.inspectLeaf(at: leafURL),
              appInspection == inspection,
              !isWorkspaceMutationRecoveryCandidate(fileURL: leafURL)
        else { throw AppStateError.invalidSessionIdentity(leafURL) }
        try validateExportArtifactSaveCopyInventory(inspection, exportSource: exportSource)
        try validateExportArtifactMutationInventory(inspection)
    }

    /// The Save Copy owner walk. Hard links match by `st_dev`/`st_ino`; case and normalization
    /// aliases match by full-path alias keys under the destination volume's case policy.
    func validateExportArtifactSaveCopyInventory(
        _ inspection: ExportArtifactLeafInspection, exportSource: DocumentSession?
    ) throws {
        let leafPath = inspection.canonicalLeafURL.path(percentEncoded: false)
        let destID: WorkspaceFileSystemIdentity? = if case let .regular(id) = inspection.state { id } else { nil }
        try validateWorkspaceSaveCopyInventoryOwnership(
            destinationIdentity: destID,
            refusalURL: inspection.canonicalLeafURL,
            excluding: exportSource.flatMap(exportSourceOwningNoFile),
            isExactDestination: { _ in false },
            overlapsDestination: {
                workspaceSaveCopyPathsOverlap(
                    $0.fileURL.path(percentEncoded: false), leafPath,
                    parentIsCaseSensitive: inspection.volumeIsCaseSensitive
                )
            }
        )
    }

    /// The workspace-mutation owner inventory: every managed session's state URL and every owned
    /// state URL, compared by full-path alias keys with the same symmetric component overlap.
    func validateExportArtifactMutationInventory(_ inspection: ExportArtifactLeafInspection) throws {
        let leafPath = inspection.canonicalLeafURL.path(percentEncoded: false)
        let owned = workspaceMutationManagedSessions().compactMap { sessionStateURL(for: $0) }
            + workspaceMutationOwnedStateURLs()
        for url in owned where workspaceSaveCopyPathsOverlap(
            url.path(percentEncoded: false), leafPath, parentIsCaseSensitive: inspection.volumeIsCaseSensitive
        ) {
            throw WorkspaceMutationError.sessionDestinationConflict(inspection.canonicalLeafURL)
        }
    }

    /// Runs one export write with this App's ownership inventory as its injected capability.
    /// The writer runs synchronously here, so no App ownership change can interleave between
    /// the inventory answer and publication.
    func writeExportArtifact(
        _ request: consuming ExportArtifactWriteRequest, exportSource: DocumentSession?
    ) -> ExportArtifactWriteOutcome {
        ExportArtifactWriter.write(request, appPrivateRoot: Self.exportAppPrivateRoot()) {
            exportArtifactDestinationOwnership(for: $0, exportSource: exportSource)
        }
    }

    #if DEBUG
        /// Owner-only wording preview. It never writes, moves, or removes a file. Set the launch
        /// environment to `displaced-original` or `unknown`; Release builds contain no entry point.
        func showExportHTMLFeedbackSmokeIfRequested(
            environment: [String: String] = ProcessInfo.processInfo.environment
        ) {
            guard let mode = environment["PLAINSONG_EXPORT_FEEDBACK_SMOKE"],
                  mode == "displaced-original" || mode == "unknown"
            else { return }
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("export-feedback-preview")
            let dir = root.appendingPathComponent(".TemporaryItems/replacement")
            let orig = dir.appendingPathComponent("original.html")
            let result = ExportHTMLOperationResult.written(.indeterminate(ExportArtifactIndeterminateWrite(
                reason: .cleanupFailed, selectedURL: root.appendingPathComponent("output.html"),
                destinationState: mode == "displaced-original" ? .holdsWriterBytes : .unknown,
                residue: .retained(orig, holding: mode == "displaced-original" ? .displacedOriginal : .unknown),
                stagingURL: dir.appendingPathComponent("stage.html"),
                itemReplacementDirectoryURL: dir,
                unprovenDirectoryURLs: [root.appendingPathComponent(".TemporaryItems")],
                residueIsInPurgeableTemporaryFolder: true
            )))
            guard let notice = ExportHTMLNoticeMapper.notice(for: result, operationID: 0) else { return }
            windowState.exportHTMLStatus = .notice(ExportHTMLNotice(
                operationID: notice.operationID, group: notice.group, severity: notice.severity,
                title: "Preview Only — \(notice.title)",
                message: "Test preview: no files were written or moved. " + notice.message, revealURL: nil
            ))
        }
    #endif

    private func exportSourceOwningNoFile(_ session: DocumentSession) -> DocumentSession? {
        let id = ObjectIdentifier(session)
        guard session.fileURL == nil, sessionStateURL(for: session) == nil,
              anchoredSessionFileBinding(for: session) == nil,
              registry.table[session: id].indeterminateWriteContext == nil,
              registry.table[session: id].indeterminateWrite == nil
        else { return nil }
        return session
    }

    private func runExportPrintPanel(_ operation: NSPrintOperation, window: NSWindow) async -> Bool {
        if let runner = windowState.exportHTMLOperations.printOperationRunner { return await runner(operation, window) }
        setExportPrintHostWindow(window)
        // Whether didRun, a cancel, or a supersede ended the sheet, the window is free
        // to host the next export panel again.
        defer { setExportPrintHostWindow(nil) }
        return await withCheckedContinuation { continuation in
            let completion = ExportPrintCompletion { continuation.resume(returning: $0) }
            let key = ObjectIdentifier(completion)
            completion.onDidRun = { [weak self] in
                self?.windowState.exportHTMLOperations.printCompletions.removeValue(forKey: key)
            }
            windowState.exportHTMLOperations.printCompletions[key] = completion
            operation.runModal(
                for: window, delegate: completion,
                didRun: #selector(ExportPrintCompletion.printOperationDidRun(_:success:contextInfo:)),
                contextInfo: nil
            )
        }
    }
}

/// The print sheet's modal callback. `resolve` resumes the awaiting task exactly once —
/// whether through AppKit's `didRun`, `dismissExportPrintSheet`, or the task's own
/// cancellation — while the registry retains the object until `didRun` actually arrives
/// because `NSPrintOperation` does not retain its delegate.
final class ExportPrintCompletion: NSObject {
    private let finish: (Bool) -> Void
    private(set) var isResolved = false
    /// Unregisters the completion from the registry; invoked only on AppKit's didRun.
    var onDidRun: (() -> Void)?

    init(_ finish: @escaping (Bool) -> Void) {
        self.finish = finish
    }

    func resolve(_ success: Bool) {
        guard !isResolved else { return }
        isResolved = true
        finish(success)
    }

    @objc func printOperationDidRun(_: NSPrintOperation, success: Bool, contextInfo _: UnsafeMutableRawPointer?) {
        onDidRun?()
        resolve(success)
    }
}
