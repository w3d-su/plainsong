import AppKit
import Foundation
import MarkdownCore
import PreviewKit
import WebKit
import WorkspaceKit

@MainActor extension AppState {
    var exportOps: ExportHTMLOperationRegistry {
        get { windowState.exportHTMLOperations } _modify { yield &windowState.exportHTMLOperations }
    }

    var canExportCurrentDocumentAsHTML: Bool {
        let supported = shownSession.fileURL.flatMap(FileKind.init(url:)) != nil
        return supported && !isExportPrintSheetActive && exportHTMLDocumentWindow != nil
    }

    static let exportHTMLWindowRegistered = Notification.Name("plainsong-export-document-window-registered")
    static let exportHTMLWorkspaceWindowIdentifier = NSUserInterfaceItemIdentifier("plainsong-workspace-window")

    var exportHTMLDocumentWindow: NSWindow? {
        if let provider = exportOps.panelWindowProvider { return provider() }
        let win = KeyWindowRouter.shared.attachedWindow(for: self)
            ?? Self.exportHTMLDocumentWindow(key: NSApp.keyWindow, main: NSApp.mainWindow)
        return win === exportOps.printHostWindow ? nil : win
    }

    static func exportHTMLDocumentWindow(key: NSWindow?, main: NSWindow?) -> NSWindow? {
        [key, main].compactMap(\.self).first { $0.identifier == exportHTMLWorkspaceWindowIdentifier }
    }

    @discardableResult func exportCurrentDocumentAsHTML() -> Task<Void, Never>? {
        beginExport(.html)
    }

    @discardableResult func beginExport(_ product: ExportProduct) -> Task<Void, Never>? {
        guard !isExportPrintSheetActive else { return nil }; supersedeActiveExportHTMLOperation()
        let snap: ExportSnap
        switch captureExportHTMLSnapshot(product: product) {
        case let .success(captured): snap = captured
        case let .failure(reason): presentExportHTMLResult(.stopped(reason)); return nil
        }
        let opID = snap.operationID; exportOps.activeOperationID = opID; exportOps.contextStopReason = nil
        exportOps.windowCloseObserver = snap.window.map {
            NotificationCenter.default.publisher(for: NSWindow.willCloseNotification, object: $0)
                .sink { [weak self] _ in self?.noteExportHTMLContextChange(.documentChanged) }
        }
        windowState.exportHTMLStatus = .exporting(operationID: opID, fileName: snap.defaultFileName, product: product)
        let task = Task { @MainActor [weak self] in
            guard let self else { return }; let res: ExportRes
            do { res = try await runExport(snap) } catch let stop as ExportStop { res = .stopped(stop) } catch {
                let fb = ExportStop.renderFailed(reason: "network-policy: \(error.localizedDescription)")
                res = .stopped(exportHTMLStopReason(for: snap) ?? fb)
            }
            if exportOps.activeOperationID == opID {
                exportOps.activeOperationID = nil; exportOps.activeTask = nil; exportOps.offscreenController = nil
                exportOps.windowCloseObserver = nil
                presentExportHTMLResult(res, operationID: opID, product: snap.product)
            }
            exportOps.didFinishOperation?(opID, res)
        }
        exportOps.activeTask = task; return task
    }

    func checkExportStop(_ snap: ExportSnap) throws {
        if let stop = exportHTMLStopReason(for: snap) { throw stop }
    }

    func captureExportHTMLSnapshot(product: ExportProduct = .html) -> Result<ExportSnap, ExportStop> {
        let ses = shownSession
        guard ses.fileURL.flatMap(FileKind.init(url:)) != nil else { return .failure(.untitledDocument) }
        guard let win = exportHTMLDocumentWindow else { return .failure(.documentChanged) }
        if let reason = exportHTMLOwnershipStopReason() { return .failure(reason) }
        guard !hasPendingEditorSource(for: ses) else { return .failure(.pendingEditorSource) }
        exportOps.lastOperationID += 1; let theme: ExportHTMLTheme = product == .print ? .light
            : .resolve(preferences.previewTheme, appearance: NSApplication.shared.effectiveAppearance)
        return .success(ExportSnap(
            operationID: exportOps.lastOperationID, session: ses, stateURL: sessionStateURL(for: ses),
            workspaceRootURL: workspaceRootURL, workspaceAccess: workspaceRootContext.workspaceAccess,
            theme: theme, lineBreaks: preferences.previewLineBreaks, product: product, window: win
        ))
    }

    func exportHTMLStopReason(for snap: ExportSnap) -> ExportStop? {
        let same: (URL?, URL?) -> Bool = { lhs, rhs in
            if let lhs, let rhs { lhs.matchesPath(rhs) } else { lhs == nil && rhs == nil }
        }
        guard exportOps.activeOperationID == snap.operationID else { return .superseded }
        guard !Task.isCancelled else { return .cancelled }
        if let reason = exportOps.contextStopReason { return reason }
        if snap.requiresWindow, snap.window == nil { return .documentChanged }
        guard let ses = snap.session, ses === shownSession, ses.version == snap.textChange.version,
              ses.fileKind == snap.textChange.fileKind, same(ses.fileURL, snap.textChange.fileURL),
              same(sessionStateURL(for: ses), snap.stateURL), !hasPendingEditorSource(for: ses)
        else { return .documentChanged }
        guard same(workspaceRootURL, snap.workspaceRootURL),
              workspaceRootContext.workspaceAccess === snap.workspaceAccess else { return .workspaceChanged }
        return exportHTMLOwnershipStopReason()
    }

    func noteExportHTMLContextChange(_ reason: ExportStop) {
        if exportOps.activeOperationID != nil { exportOps.contextStopReason = exportOps.contextStopReason ?? reason }
    }

    func supersedeActiveExportHTMLOperation() {
        exportOps.activeOperationID = nil; exportOps.windowCloseObserver = nil; exportOps.activeTask?.cancel()
        exportOps.activeTask = nil; windowState.exportHTMLStatus = nil
        exportOps.offscreenController?.invalidate(); exportOps.presentedPanel?.cancel(nil); dismissExportPrintSheet()
    }

    private func runExport(_ snap: ExportSnap) async throws -> ExportRes {
        let store = exportOps.websiteDataStoreProvider?()
        let ctrl = try await PreviewController.makeHTMLExportController(websiteDataStore: store)
        defer { ctrl.invalidate() }; try checkExportStop(snap)
        ctrl.webView.frame = CGRect(x: 0, y: 0, width: 800, height: 600); ctrl.setAllowsRemoteImages(false)
        ctrl.setTheme(snap.theme.rawValue); ctrl.setLineBreaks(snap.lineBreaks)
        ctrl.setWorkspaceAssetRoot(snap.workspaceRootURL); exportOps.offscreenController = ctrl
        if snap.product == .print { return try await runExportPrint(snap, controller: ctrl) }
        let (destURL, disp) = try await pickExportDestination(for: snap)
        let export = try await renderStaticExportHTML(snap, controller: ctrl)
        if snap.product == .pdf {
            return try await writeExportPDF(snap, controller: ctrl, url: destURL, disp: disp, export: export)
        }
        try await awaitPreparedExport(snap); guard case let .ready(html, _, _) = export
        else { throw ExportStop.renderFailed(reason: "missing-export-result") }
        let req = ExportArtifactWriteRequest(destinationURL: destURL, kind: .html, disposition: disp,
                                             bytes: Data(html.utf8))
        return commitExportArtifact(snap, request: req, omitted: export.omittedImageCount)
    }

    private func pickExportDestination(for snap: ExportSnap) async throws -> (URL, ExportArtifactDisposition) {
        let ext = snap.product == .html ? "html" : "pdf", src = snap.textChange.text, url = snap.textChange.fileURL
        let task = Task.detached(priority: .userInitiated) { ExportFileName.make(for: url,
                                                                                 source: src, pathExtension: ext) }
        let name = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        try checkExportStop(snap)
        windowState.exportHTMLStatus = .exporting(operationID: snap.operationID, fileName: name, product: snap.product)
        let destURL = await withExportPanel(snap.operationID) {
            let req = ExportHTMLDestinationRequest(defaultFileName: name,
                                                   directoryURL: snap.defaultDirectoryURL, allowedExtension: ext)
            if let chooser = exportOps.destinationChooser { return await chooser(req) }
            return await presentExportHTMLSavePanel(req, window: snap.window)
        }
        try checkExportStop(snap); guard let destURL else { throw ExportStop.cancelled }
        let disp: ExportArtifactDisposition
        switch ExportArtifactWriter.inspectDestination(at: destURL, kind: snap.product == .pdf ? .pdf : .html) {
        case .newLeaf: disp = .createNew
        case let .existingRegularFile(id): disp = .replaceConfirmed(id)
        case let .refused(failure): throw ExportStop.destinationRefused(failure)
        }
        if let pause = exportOps.didInspectDestination { await pause() }
        try checkExportStop(snap); return (destURL, disp)
    }

    func renderStaticExportHTML(_ snap: ExportSnap,
                                controller: PreviewController) async throws -> PreviewHTMLExportResult
    {
        let render = await controller.renderForExport(snap.textChange); try checkExportStop(snap)
        guard case let .completed(renderID) = render else {
            if case let .failed(reason, _) = render { throw ExportStop.renderFailed(reason: reason) }
            throw ExportStop.renderFailed(reason: "missing-render")
        }
        let export = await controller.exportHTML(matchingRenderID: renderID); try checkExportStop(snap)
        if case let .failed(reason, _, _) = export { throw ExportStop.renderFailed(reason: reason) }; return export
    }

    func presentExportHTMLResult(_ result: ExportRes, operationID: UInt64 = 0, product: ExportProduct = .html) {
        let notice = ExportHTMLNoticeMapper.notice(for: result, operationID: operationID, product: product)
        windowState.exportHTMLStatus = notice.map(ExportHTMLStatus.notice)
    }

    func cancelExportHTML() {
        exportOps.activeTask?.cancel(); exportOps.presentedPanel?.cancel(nil)
        dismissExportPrintSheet(); exportOps.offscreenController?.invalidate(); windowState.exportHTMLStatus = nil
    }

    func flushAutosaveAfterWindowResignedKey() {
        if exportOps.panelOperationID == nil { flushAutosaveIfNeeded() }
    }

    func dismissExportHTMLNotice() {
        if case .notice = windowState.exportHTMLStatus { windowState.exportHTMLStatus = nil }
    }
}
