import Foundation
import MarkdownCore
import PreviewKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WebKit

enum IOSDocumentExportKind: String, Identifiable {
    case html, pdf, print
    var id: String {
        rawValue
    }

    var pathExtension: String {
        self == .html ? "html" : "pdf"
    }

    var contentType: UTType {
        self == .html ? .html : .pdf
    }

    var title: String {
        self == .html ? "Export as HTML" : (self == .pdf ? "Export as PDF" : "Print")
    }
}

struct IOSExportedFileDocument: FileDocument {
    static var readableContentTypes: [UTType] {
        [.html, .pdf]
    }

    let data: Data
    init(data: Data) {
        self.data = data
    }

    init(configuration _: ReadConfiguration) throws {
        throw CocoaError(.fileReadUnknown)
    }

    func fileWrapper(configuration _: WriteConfiguration) throws -> FileWrapper {
        .init(regularFileWithContents: data)
    }
}

enum IOSExportTheme {
    static func resolve(kind: IOSDocumentExportKind, preference: String, systemIsDark: Bool) -> String {
        kind == .print ? "light"
            : ((preference == "light" || preference == "dark") ? preference : (systemIsDark ? "dark" : "light"))
    }
}

enum IOSPrintPage {
    static let letter = CGSize(width: 612, height: 792), a4 = CGSize(width: 595.2, height: 841.8), margin: CGFloat = 36
    static func defaultPaperSize(locale: Locale = .current) -> CGSize {
        locale.measurementSystem == .us ? letter : a4
    }

    static func defaultImageableRect(locale: Locale = .current) -> CGRect {
        let sz = defaultPaperSize(locale: locale)
        return CGRect(x: margin, y: margin, width: sz.width - margin * 2, height: sz.height - margin * 2)
    }

    static func imageableAspect(printableRect rc: CGRect) -> CGFloat? {
        (rc.width > 0 && rc.height > 0) ? rc.height / rc.width : nil
    }

    static func defaultImageableAspect(locale: Locale = .current) -> CGFloat {
        let rc = defaultImageableRect(locale: locale); return rc.height / rc.width
    }
}

@MainActor final class IOSDocumentExportController: ObservableObject {
    @Published var isPresented = false
    @Published var file: IOSExportedFileDocument?
    @Published var contentType: UTType = .html
    @Published var filename = "Untitled.html"
    @Published private(set) var isRunning = false
    @Published private(set) var status: String?

    weak var windowScene: UIWindowScene?
    private var task: Task<Void, Never>?, runID: UInt64 = 0
    private(set) var completionNote: String?
    var onNote: ((String) -> Void)?, onFailure: ((String) -> Void)?
    var presentPrintOverride: ((Data, String, String) -> Void)?, onPrintAspect: ((CGFloat) -> Void)?
    var onPrepareForTesting: (@MainActor () async -> Void)?

    private static let reasonMsg: [String: String] = [
        "cancelled": "The export was cancelled.", "timeout": "The preview took too long to prepare. Try again.",
        "stale-or-missing-render": "The preview was not ready to export. Try again.",
        "invalidated": "The export was interrupted. Try again.",
        "web-content-terminated": "The export was interrupted. Try again.",
    ]

    private static func pdfMessage(_ err: Error) -> String {
        switch err as? ExportPDFCaptureError {
        case .invalidated, .webContentProcessTerminated: "The export was interrupted. Try again."
        case .geometryUnstable: "The page layout did not settle. Try again."
        case .oversizeAtomicBox: "A diagram, image, or formula is taller than one PDF page."
        case .oversizeCaptureArea: "A page is too large to export as PDF."
        case .breakCrossesPositionedContent: "A page break would cut through content that cannot be split."
        case .pageCountMismatch: "The PDF pages did not match the layout. Try again."
        case .emptyDocument: "The PDF was empty."
        case .captureFailed, nil: "The PDF could not be created. Try again."
        }
    }

    fileprivate struct ExportJob {
        let runID: UInt64, kind: IOSDocumentExportKind, source: DocumentTextChange
        let assetAccess: PreviewAssetAccessContext?, theme: String
        let assetReader: (any PreviewAssetReading)?, isCurrent: @MainActor () -> Bool
    }

    func cancel() {
        task?.cancel(); task = nil; runID &+= 1; isRunning = false; status = nil; file = nil
        completionNote = nil; isPresented = false
    }

    func begin(_ kind: IOSDocumentExportKind, source: DocumentTextChange, assetAccess: PreviewAssetAccessContext?,
               theme: String, assetReader: (any PreviewAssetReading)?,
               isCurrent: @escaping @MainActor () -> Bool = { true })
    {
        guard !isRunning else { return }; runID &+= 1
        let job = ExportJob(runID: runID, kind: kind, source: source, assetAccess: assetAccess,
                            theme: theme, assetReader: assetReader, isCurrent: isCurrent)
        isRunning = true; status = kind == .html ? "Preparing HTML…" : "Preparing PDF…"
        task?.cancel(); task = Task { [weak self] in await self?.run(job) }
    }

    func finishPresentation(_ result: Result<URL, Error>) {
        defer { completionNote = nil; file = nil }
        switch result {
        case .success: if let note = completionNote, !note.isEmpty { onNote?(note) }
        case let .failure(err): if (err as? CocoaError)?.code != .userCancelled { onFailure?(err.localizedDescription) }
        }
    }

    private func run(_ job: ExportJob) async {
        var keepRunning = false; defer { if runID == job.runID, !keepRunning { isRunning = false; status = nil } }
        let stopped: () -> Bool = { self.runID != job.runID || Task.isCancelled || !job.isCurrent() }
        if let hook = onPrepareForTesting { await hook(); if stopped() { return } }; let preview: PreviewController
        do { preview = try await PreviewController.makeHTMLExportController() } catch {
            if !stopped() { onFailure?("The export could not be prepared. Try again.") }; return
        }
        if let rdr = job.assetReader { preview.installAssetReader(rdr) }
        preview.setAllowsRemoteImages(false); preview.setTheme(job.theme)
        let frame = CGRect(x: 0, y: 0, width: 800, height: 1100); preview.webView.frame = frame
        let sc = windowScene ?? UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first { $0.activationState != .unattached }
        let win = sc.map { scene -> UIWindow in
            let wn = UIWindow(windowScene: scene), rt = UIViewController()
            wn.frame = frame; wn.rootViewController = rt; wn.windowLevel = .normal - 1; wn.alpha = 0; wn
                .isHidden = false
            rt.view.addSubview(preview.webView); preview.webView.frame = rt.view.bounds
            preview.webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]; return wn
        }
        defer { preview.invalidate(); preview.webView.removeFromSuperview(); win?.isHidden = true }
        guard !stopped() else { return }
        guard case let .completed(renderID) = await preview.renderForExport(job.source, assetAccess: job.assetAccess)
        else { if !stopped() { onFailure?("The export could not be completed. Try again.") }; return }
        guard !stopped(), let out = job.kind == .html
            ? await buildHTML(renderID: renderID, preview: preview, stopped: stopped)
            : await buildPDF(kind: job.kind, preview: preview, stopped: stopped) else { return }
        keepRunning = await deliver(out, job: job, stopped: stopped)
    }

    private func buildHTML(renderID: Int, preview: PreviewController,
                           stopped: () -> Bool) async -> (bytes: Data, note: String)?
    {
        let html = await preview.exportHTML(matchingRenderID: renderID); if stopped() { return nil }
        guard case let .ready(markup, _, _) = html else {
            if case let .failed(why, _, _) = html {
                onFailure?(Self.reasonMsg[why] ?? "The export could not be completed. Try again.")
            }
            return nil
        }
        let cnt = html.omittedImageCount
        let note = cnt == 0 ? "" : (cnt == 1 ? "1 image was replaced with a placeholder."
            : "\(cnt) images were replaced with placeholders.")
        return (Data(markup.utf8), note)
    }

    private func deliver(_ out: (bytes: Data, note: String), job: ExportJob, stopped: () -> Bool) async -> Bool {
        let (text, fileURL, ext) = (job.source.text, job.source.fileURL, job.kind.pathExtension)
        let name = await Task.detached(priority: .userInitiated) {
            ExportFileName.make(for: fileURL, source: text, pathExtension: ext)
        }.value
        guard !stopped() else { return false }; filename = name; contentType = job.kind.contentType
        if job.kind == .print {
            let base = (name as NSString).deletingPathExtension, jobName = base.isEmpty ? name : base
            if let over = presentPrintOverride { over(out.bytes, jobName, out.note); return false }
            let ctrl = UIPrintInteractionController.shared, info = UIPrintInfo.printInfo()
            info.outputType = .general; info.jobName = jobName; ctrl.printInfo = info; ctrl.printingItem = out.bytes
            ctrl.present(animated: true) { [weak self] _, completed, err in
                guard let self else { return }; if runID == job.runID { isRunning = false; status = nil }
                if let err { onFailure?(err.localizedDescription) } else if completed, !out.note.isEmpty {
                    onNote?(out.note)
                }
            }
            return true
        }
        file = .init(data: out.bytes); completionNote = out.note; isPresented = true; return false
    }

    private func buildPDF(kind: IOSDocumentExportKind, preview: PreviewController,
                          stopped: () -> Bool) async -> (bytes: Data, note: String)?
    {
        if kind == .print, presentPrintOverride == nil, !UIPrintInteractionController.isPrintingAvailable {
            onFailure?("Printing is not available on this device."); return nil
        }
        status = kind == .print ? "Preparing to print…" : "Creating PDF…"
        let js = "return Promise.all(Array.from(document.querySelectorAll('#preview-root img')).map((i)=>i.complete?" +
            "(i.naturalWidth>0?0:1):new Promise((r)=>{const d=()=>r(i.naturalWidth>0?0:1);" +
            "i.addEventListener('load',d,{once:true});i.addEventListener('error',d,{once:true});setTimeout(d,1500);})" +
            ")).then((c)=>c.reduce((s,n)=>s+n,0));"
        let failed = await (try? preview.webView.callAsyncJavaScript(js, contentWorld: .page) as? NSNumber)?
            .intValue ?? 0
        if stopped() { return nil }; var notes = failed == 0 ? [String]()
            : [failed == 1 ? "1 image could not be loaded." : "\(failed) images could not be loaded."]
        let aspect: CGFloat? = kind == .print ? IOSPrintPage.defaultImageableAspect() : nil
        if let aspect { onPrintAspect?(aspect) }
        do {
            let doc = try await preview.captureExportPDF(pageAspect: aspect); if stopped() { return nil }
            guard !doc.data.isEmpty else { onFailure?("The PDF was empty."); return nil }
            if !doc.shrunkPages.isEmpty { notes.append("Some wide pages were scaled down to fit the PDF page limit.") }
            return (doc.data, notes.joined(separator: " "))
        } catch is CancellationError {} catch { if !stopped() { onFailure?(Self.pdfMessage(error)) } }
        return nil
    }
}
