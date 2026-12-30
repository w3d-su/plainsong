import AppKit
import Foundation
import MarkdownCore
import PDFKit
import PreviewKit
import UniformTypeIdentifiers
import WorkspaceKit

@MainActor extension AppState {
    @discardableResult func exportCurrentDocumentAsPDF() -> Task<Void, Never>? {
        beginExport(.pdf)
    }

    @discardableResult func printCurrentDocument() -> Task<Void, Never>? {
        beginExport(.print)
    }

    var isExportPrintSheetActive: Bool {
        exportOps.printHostWindow != nil || exportOps.printCompletions.values.contains { !$0.isResolved }
    }

    func dismissExportPrintSheet() {
        if let win = exportOps.printHostWindow, let sheet = win.attachedSheet {
            win.endSheet(sheet, returnCode: .cancel)
        }
        setPrintHost(nil); exportOps.printCompletions.values.filter { !$0.isResolved }.forEach { $0.resolve(false) }
    }

    private func setPrintHost(_ window: NSWindow?) {
        guard exportOps.printHostWindow !== window else { return }; exportOps.printHostWindow = window
        NotificationCenter.default.post(name: AppState.exportHTMLWindowRegistered, object: window)
    }

    func withExportPanel<T>(_ operationID: UInt64, body: () async -> T) async -> T {
        exportOps.panelOperationID = operationID
        defer { if exportOps.panelOperationID == operationID { exportOps.panelOperationID = nil } }
        return await body()
    }

    func runExportPrint(_ snap: ExportSnap, controller: PreviewController) async throws -> ExportRes {
        guard case .ready = try await renderStaticExportHTML(snap, controller: controller) else {
            throw ExportStop.renderFailed(reason: "missing-export-result")
        }
        let baseInfo = exportOps.lastPrintInfo ?? NSPrintInfo.shared
        guard let info = exportOps.printInfoProvider?() ?? baseInfo.copy() as? NSPrintInfo else {
            throw ExportStop.renderFailed(reason: "print-info")
        }
        let rect = info.imageablePageBounds
        let aspect = (rect.width > 0 && rect.height > 0) ? (rect.height / rect.width) : 1
        let doc = try await capturePDF(snap, controller: controller, pageAspect: aspect)
        if let pause = exportOps.didPrepareArtifact { await pause() }; try checkExportStop(snap)
        guard let pdfDoc = PDFDocument(data: doc.data) else { throw ExportStop.renderFailed(reason: "print-document") }
        guard let win = snap.window else { throw ExportStop.documentChanged }; exportOps.printDocumentObserver?(pdfDoc)
        guard let op = pdfDoc.printOperation(for: info, scalingMode: .pageScaleToFit, autoRotate: false) else {
            throw ExportStop.renderFailed(reason: "print-operation")
        }
        op.showsPrintPanel = !exportOps.printPanelSuppressedForTesting; op.showsProgressPanel = op.showsPrintPanel
        let printed = await withExportPanel(snap.operationID) {
            if let runner = exportOps.printOperationRunner { return await runner(op, win) }
            setPrintHost(win); defer { setPrintHost(nil) }
            return await withCheckedContinuation { cont in
                let comp = ExportPrintCompletion { cont.resume(returning: $0) }, key = ObjectIdentifier(comp)
                comp.onDidRun = { [weak self] in self?.exportOps.printCompletions.removeValue(forKey: key) }
                exportOps.printCompletions[key] = comp
                let sel = #selector(ExportPrintCompletion.printOperationDidRun(_:success:contextInfo:))
                op.runModal(for: win, delegate: comp, didRun: sel, contextInfo: nil)
            }
        }
        guard printed else { try checkExportStop(snap); throw ExportStop.cancelled }
        let saved = (NSPrintInfo.shared.copy() as? NSPrintInfo) ?? NSPrintInfo(), chosen = op.printInfo
        saved.printer = chosen.printer; saved.paperName = chosen.paperName
        saved.paperSize = chosen.paperSize; saved.orientation = chosen.orientation
        exportOps.lastPrintInfo = saved; return .printed
    }

    func capturePDF(
        _ snap: ExportSnap, controller: PreviewController, pageAspect: CGFloat? = nil
    ) async throws -> ExportPDFDocument {
        do {
            if let pageAspect { return try await controller.captureExportPDF(pageAspect: pageAspect) }
            return try await controller.captureExportPDF()
        } catch {
            try checkExportStop(snap); if error is CancellationError { throw ExportStop.cancelled }
            if let err = error as? ExportPDFCaptureError { throw ExportStop.captureFailed(err) }
            throw ExportStop.renderFailed(reason: "pdf-capture: \(error.localizedDescription)")
        }
    }

    func finalizeFileExport(
        _ snap: ExportSnap, controller: PreviewController, url: URL, disp: ExportArtifactDisposition,
        export: PreviewHTMLExportResult
    ) async throws -> ExportRes {
        let bytes: Data, shrunk: [ExportPDFShrunkPage]
        if snap.product == .pdf {
            let doc = try await capturePDF(snap, controller: controller)
            if let pause = exportOps.didPrepareArtifact { await pause() }; try checkExportStop(snap)
            guard !doc.data.isEmpty else { throw ExportStop.captureFailed(.emptyDocument) }
            bytes = doc.data; shrunk = doc.shrunkPages
        } else {
            if let pause = exportOps.didPrepareArtifact { await pause() }; try checkExportStop(snap)
            guard case let .ready(html, _, _) = export else {
                throw ExportStop.renderFailed(reason: "missing-export-result")
            }
            bytes = Data(html.utf8); shrunk = []
        }
        let outcome: ExportArtifactWriteOutcome = if let injected = exportOps.injectedWriteOutcome { injected } else {
            writeExportArtifact(ExportArtifactWriteRequest(
                destinationURL: url, kind: snap.product == .pdf ? .pdf : .html, disposition: disp, bytes: bytes
            ), exportSource: snap.session)
        }
        if case let .committed(cm) = outcome {
            return .exported(cm, omittedImageCount: export.omittedImageCount, shrunkPages: shrunk)
        }
        return .written(outcome)
    }

    func presentExportHTMLSavePanel(_ req: ExportHTMLDestinationRequest, window: NSWindow?) async -> URL? {
        let panel = NSSavePanel()
        panel.title = req.allowedExtension == "pdf" ? "Export as PDF" : "Export as HTML"; panel.prompt = "Export"
        panel.allowedContentTypes = UTType(filenameExtension: req.allowedExtension).map { [$0] } ?? []
        panel.nameFieldStringValue = req.defaultFileName; panel.directoryURL = req.directoryURL
        panel.canCreateDirectories = true; panel.isExtensionHidden = false
        panel.setAccessibilityLabel(req.accessibilityLabel); exportOps.presentedPanel = panel
        defer { if exportOps.presentedPanel === panel { exportOps.presentedPanel = nil } }
        guard let window else { return nil }
        if let presenter = exportOps.savePanelPresenter { return await presenter(panel, window) }
        return await withCheckedContinuation { cont in
            panel.beginSheetModal(for: window) { cont.resume(returning: $0 == .OK ? panel.url : nil) }
        }
    }

    func exportHTMLOwnershipStopReason() -> ExportStop? {
        if hasWorkspaceMutationRecoveryLoadFailure { return .recoveryStoresUnavailable }
        for ses in workspaceSaveCopyOwnershipCandidates() {
            let rec = registry[ses]
            if anchoredSessionFileBinding(for: ses) == nil, rec.indeterminateWriteContext == nil {
                switch rec.unanchoredOwnershipProof {
                case .proven, .untitled: break
                case .unavailable, .none: return .unprovenDocumentOwnership
                }
            }
        }
        return nil
    }

    func exportArtifactDestinationOwnership(
        for insp: ExportArtifactLeafInspection, exportSource: DocumentSession?
    ) -> ExportArtifactOwnershipDecision {
        do {
            let leaf = insp.canonicalLeafURL; try validateWorkspaceMutationRecoveryStoresLoaded(at: leaf)
            guard case let .success(appInsp) = ExportArtifactWriter.inspectLeaf(at: leaf), appInsp == insp,
                  !isWorkspaceMutationRecoveryCandidate(fileURL: leaf)
            else { throw AppStateError.invalidSessionIdentity(leaf) }
            try validateExportArtifactSaveCopyInventory(insp, exportSource: exportSource)
            try validateExportArtifactMutationInventory(insp); return .permitted
        } catch { return .refused }
    }

    func validateExportArtifactSaveCopyInventory(
        _ insp: ExportArtifactLeafInspection, exportSource: DocumentSession?
    ) throws {
        let leafPath = insp.canonicalLeafURL.path(percentEncoded: false), cs = insp.volumeIsCaseSensitive
        let destID: WSFileID? = if case let .regular(id) = insp.state { id } else { nil }
        let excluded: DocumentSession? = exportSource.flatMap { ses in
            let rec = registry[ses]
            guard ses.fileURL == nil, sessionStateURL(for: ses) == nil, anchoredSessionFileBinding(for: ses) == nil,
                  rec.indeterminateWriteContext == nil, rec.indeterminateWrite == nil else { return nil }
            return ses
        }
        try validateWorkspaceSaveCopyInventoryOwnership(
            destinationIdentity: destID, refusalURL: insp.canonicalLeafURL, excluding: excluded,
            isExactDestination: { _ in false }, overlapsDestination: {
                workspaceSaveCopyPathsOverlap($0.fileURL.path(percentEncoded: false),
                                              leafPath, parentIsCaseSensitive: cs)
            }
        )
    }

    func validateExportArtifactMutationInventory(_ insp: ExportArtifactLeafInspection) throws {
        let leafPath = insp.canonicalLeafURL.path(percentEncoded: false), cs = insp.volumeIsCaseSensitive
        let owned = workspaceMutationManagedSessions().compactMap { sessionStateURL(for: $0) }
            + workspaceMutationOwnedStateURLs()
        for url in owned where workspaceSaveCopyPathsOverlap(
            url.path(percentEncoded: false), leafPath, parentIsCaseSensitive: cs
        ) {
            throw WorkspaceMutationError.sessionDestinationConflict(insp.canonicalLeafURL)
        }
    }

    func writeExportArtifact(
        _ request: consuming ExportArtifactWriteRequest, exportSource: DocumentSession?
    ) -> ExportArtifactWriteOutcome {
        ExportArtifactWriter.write(request, appPrivateRoot: Self.exportAppPrivateRoot()) {
            exportArtifactDestinationOwnership(for: $0, exportSource: exportSource)
        }
    }

    nonisolated static func exportAppPrivateRoot(
        environment: [String: String] = ProcessInfo.processInfo.environment, homeDirectory: String = NSHomeDirectory()
    ) -> URL? {
        guard let cid = environment["APP_SANDBOX_CONTAINER_ID"], !cid.isEmpty else { return nil }
        let comps = homeDirectory.split(separator: "/", omittingEmptySubsequences: true)
        let suffix = ["Library", "Containers", cid, "Data"]
        guard homeDirectory.hasPrefix("/"), comps.count > suffix.count,
              zip(comps.suffix(suffix.count), suffix).allSatisfy({ $0.utf8.elementsEqual($1.utf8) }) else { return nil }
        return URL(fileURLWithPath: homeDirectory, isDirectory: true)
    }

    #if DEBUG
        func showExportHTMLFeedbackSmokeIfRequested(
            environment: [String: String] = ProcessInfo.processInfo.environment
        ) {
            guard let mode = environment["PLAINSONG_EXPORT_FEEDBACK_SMOKE"],
                  mode == "displaced-original" || mode == "unknown" else { return }
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("export-feedback-preview")
            let dir = root.appendingPathComponent(".TemporaryItems/replacement"), disp = mode == "displaced-original"
            let rep = dir.appendingPathComponent("original.html")
            let write = ExportArtifactIndeterminateWrite(
                reason: .cleanupFailed, selectedURL: root.appendingPathComponent("output.html"),
                destinationState: disp ? .holdsWriterBytes : .unknown,
                residue: .retained(rep, holding: disp ? .displacedOriginal : .unknown),
                stagingURL: dir.appendingPathComponent("stage.html"), itemReplacementDirectoryURL: dir,
                unprovenDirectoryURLs: [root.appendingPathComponent(".TemporaryItems")],
                residueIsInPurgeableTemporaryFolder: true
            )
            guard let nt = ExportHTMLNoticeMapper.notice(for: .written(.indeterminate(write)), operationID: 0)
            else { return }
            let preview = ExportHTMLNotice(
                operationID: nt.operationID, group: nt.group, severity: nt.severity,
                title: "Preview Only — \(nt.title)",
                message: "Test preview: no files were written or moved. " + nt.message, revealURL: nil
            )
            windowState.exportHTMLStatus = .notice(preview)
        }
    #endif
}

final class ExportPrintCompletion: NSObject {
    private let finish: (Bool) -> Void; private(set) var isResolved = false; var onDidRun: (() -> Void)?
    init(_ finish: @escaping (Bool) -> Void) {
        self.finish = finish
    }

    func resolve(_ success: Bool) {
        guard !isResolved else { return }; isResolved = true; finish(success)
    }

    @objc func printOperationDidRun(_: NSPrintOperation, success: Bool, contextInfo _: UnsafeMutableRawPointer?) {
        onDidRun?(); resolve(success)
    }
}
