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
        switch self {
        case .html: "Export as HTML"
        case .pdf: "Export as PDF"
        case .print: "Print"
        }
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
        FileWrapper(regularFileWithContents: data)
    }
}

/// The preview theme frozen into one export (Mac `ExportHTMLTheme`): Print is always
/// light, because paper is white and backgrounds are not printed. HTML and PDF resolve
/// `system` to the appearance at invocation, so the file never changes theme later.
enum IOSExportTheme {
    static func resolve(kind: IOSDocumentExportKind, preference: String, systemIsDark: Bool) -> String {
        if kind == .print { return "light" }
        return preference == "light" || preference == "dark" ? preference : (systemIsDark ? "dark" : "light")
    }
}

/// The paper aspect a printed PDF is planned for (Mac: `exportPrintPageAspect`). iOS asks
/// for paper only once the print panel is up, so the plan uses the locale's default sheet:
/// US Letter where the locale measures in US units, A4 otherwise. The printable area is a
/// fixed half-inch margin. `UIPrintPaper.bestPaper` is not given an empty paper list; that
/// result is undocumented. Choosing another sheet in the panel scales this PDF. It does
/// not plan the pages again.
enum IOSPrintPage {
    static let letter = CGSize(width: 612, height: 792)
    static let a4 = CGSize(width: 595.2, height: 841.8)
    /// Half an inch, in PDF points.
    static let margin: CGFloat = 36

    static func defaultPaperSize(locale: Locale = .current) -> CGSize {
        locale.measurementSystem == .us ? letter : a4
    }

    static func defaultImageableRect(locale: Locale = .current) -> CGRect {
        let size = defaultPaperSize(locale: locale)
        return CGRect(x: margin, y: margin, width: size.width - margin * 2, height: size.height - margin * 2)
    }

    static func imageableAspect(printableRect: CGRect) -> CGFloat? {
        guard printableRect.width > 0, printableRect.height > 0 else { return nil }
        return printableRect.height / printableRect.width
    }

    static func defaultImageableAspect(locale: Locale = .current) -> CGFloat {
        let rect = defaultImageableRect(locale: locale)
        return rect.height / rect.width
    }
}

/// One user export. HTML and PDF share the Mac offscreen preview: a dedicated export
/// controller whose content rule blocks every HTTP(S) load, a non-persistent data store,
/// remote images forced off, then the existing render barrier. Local images load through
/// the scene's grant reader. PDF continues into the same page planner and WebKit capture.
@MainActor
final class IOSDocumentExportController: ObservableObject {
    @Published var isPresented = false
    @Published var file: IOSExportedFileDocument?
    @Published var contentType: UTType = .html
    @Published var filename = "Untitled.html"
    @Published private(set) var isRunning = false
    @Published private(set) var status: String?

    weak var windowScene: UIWindowScene?
    private var task: Task<Void, Never>?
    private(set) var completionNote: String?
    var onNote: ((String) -> Void)?
    var onFailure: ((String) -> Void)?
    var presentPrintOverride: ((Data, String, String) -> Void)?
    /// Test seam: observes the paper aspect a printed PDF was planned for.
    var onPrintAspect: ((CGFloat) -> Void)?
    /// Test seam: suspends a run before it builds the preview.
    var onPrepareForTesting: (@MainActor () async -> Void)?
    private var runID: UInt64 = 0

    fileprivate struct ExportJob {
        let runID: UInt64
        let kind: IOSDocumentExportKind
        let source: DocumentTextChange
        let assetAccess: PreviewAssetAccessContext?
        let theme: String
        let assetReader: (any PreviewAssetReading)?
        let isCurrent: @MainActor () -> Bool
    }

    /// Stops a running export and lets another begin immediately. The stopped run's
    /// cleanup cannot clear the newer one.
    func cancel() {
        task?.cancel()
        task = nil
        runID &+= 1
        isRunning = false
        status = nil
        file = nil
        completionNote = nil
        isPresented = false
    }

    func begin(
        _ kind: IOSDocumentExportKind,
        source: DocumentTextChange,
        assetAccess: PreviewAssetAccessContext?,
        theme: String,
        assetReader: (any PreviewAssetReading)?,
        isCurrent: @escaping @MainActor () -> Bool = { true }
    ) {
        guard !isRunning else { return }
        runID &+= 1
        let job = ExportJob(
            runID: runID, kind: kind, source: source, assetAccess: assetAccess,
            theme: theme, assetReader: assetReader, isCurrent: isCurrent
        )
        isRunning = true
        status = kind == .html ? "Preparing HTML…" : "Preparing PDF…"
        task?.cancel()
        task = Task { [weak self] in await self?.run(job) }
    }

    func finishPresentation(_ result: Result<URL, Error>) {
        defer {
            completionNote = nil
            file = nil
        }
        switch result {
        case .success:
            if let completionNote, !completionNote.isEmpty { onNote?(completionNote) }
        case let .failure(error):
            if (error as? CocoaError)?.code == .userCancelled { return }
            onFailure?(error.localizedDescription)
        }
    }

    private func run(_ job: ExportJob) async {
        var keepRunningForPrint = false
        defer {
            if runID == job.runID, !keepRunningForPrint {
                isRunning = false
                status = nil
            }
        }
        let stopped: () -> Bool = { self.runID != job.runID || Task.isCancelled || !job.isCurrent() }
        if let onPrepareForTesting {
            await onPrepareForTesting()
            if stopped() { return }
        }
        guard let preview = await preparePreview(job: job, stopped: stopped) else { return }
        let host = IOSExportPreviewHost(webView: preview.webView, windowScene: windowScene)
        defer {
            preview.invalidate()
            host.remove()
        }
        guard case let .completed(renderID) = await preview.renderForExport(job.source, assetAccess: job.assetAccess)
        else {
            if !stopped() { onFailure?(Self.explain("render-failed")) }
            return
        }
        if stopped() { return }
        let output = job.kind == .html
            ? await buildHTMLPayload(renderID: renderID, preview: preview, stopped: stopped)
            : await buildPDFPayload(kind: job.kind, preview: preview, stopped: stopped)
        guard let output else { return }
        let name = await Self.resolveFileName(source: job.source, pathExtension: job.kind.pathExtension)
        if stopped() { return }
        keepRunningForPrint = deliver(output, name: name, job: job)
    }
}

private extension IOSDocumentExportController {
    func preparePreview(job: ExportJob, stopped: () -> Bool) async -> PreviewController? {
        let preview: PreviewController
        do {
            preview = try await PreviewController.makeHTMLExportController()
        } catch {
            if !stopped() { onFailure?("The export could not be prepared. Try again.") }
            return nil
        }
        if let reader = job.assetReader { preview.installAssetReader(reader) }
        // D1: export never follows the live preview's remote-image preference.
        preview.setAllowsRemoteImages(false)
        preview.setTheme(job.theme)
        return stopped() ? nil : preview
    }

    func deliver(_ output: (bytes: Data, note: String), name: String, job: ExportJob) -> Bool {
        filename = name
        contentType = job.kind.contentType
        if job.kind == .print {
            let base = (name as NSString).deletingPathExtension
            let jobName = base.isEmpty ? name : base
            if let presentPrintOverride {
                presentPrintOverride(output.bytes, jobName, output.note)
                return false
            }
            presentPrint(output.bytes, jobName: jobName, note: output.note, runID: job.runID)
            return true
        }
        file = IOSExportedFileDocument(data: output.bytes)
        completionNote = output.note
        isPresented = true
        return false
    }

    func buildHTMLPayload(
        renderID: Int, preview: PreviewController, stopped: () -> Bool
    ) async -> (bytes: Data, note: String)? {
        let html = await preview.exportHTML(matchingRenderID: renderID)
        if stopped() { return nil }
        guard case let .ready(markup, _, _) = html else {
            if case let .failed(reason, _, _) = html { onFailure?(Self.explain(reason)) }
            return nil
        }
        let omitted = html.omittedImageCount
        let note = if omitted == 0 {
            ""
        } else if omitted == 1 {
            "1 image was replaced with a placeholder."
        } else {
            "\(omitted) images were replaced with placeholders."
        }
        return (Data(markup.utf8), note)
    }

    func buildPDFPayload(
        kind: IOSDocumentExportKind, preview: PreviewController, stopped: () -> Bool
    ) async -> (bytes: Data, note: String)? {
        if kind == .print, presentPrintOverride == nil, !UIPrintInteractionController.isPrintingAvailable {
            onFailure?("Printing is not available on this device.")
            return nil
        }
        status = kind == .print ? "Preparing to print…" : "Creating PDF…"
        let failedCount = await Self.countFailedImages(in: preview.webView)
        if stopped() { return nil }
        var notes: [String] = []
        if failedCount > 0 {
            notes.append(
                failedCount == 1 ? "1 image could not be loaded." : "\(failedCount) images could not be loaded."
            )
        }
        let aspect: CGFloat? = kind == .print ? IOSPrintPage.defaultImageableAspect() : nil
        if let aspect { onPrintAspect?(aspect) }
        return await capturePDF(preview: preview, aspect: aspect, notes: notes, stopped: stopped)
    }

    func capturePDF(
        preview: PreviewController, aspect: CGFloat?, notes: [String], stopped: () -> Bool
    ) async -> (bytes: Data, note: String)? {
        var allNotes = notes
        do {
            let document = try await preview.captureExportPDF(pageAspect: aspect)
            if stopped() { return nil }
            guard !document.data.isEmpty else {
                onFailure?("The PDF was empty.")
                return nil
            }
            if !document.shrunkPages.isEmpty {
                allNotes.append("Some wide pages were scaled down to fit the PDF page limit.")
            }
            return (document.data, allNotes.joined(separator: " "))
        } catch let error as ExportPDFCaptureError {
            if !stopped() { onFailure?(Self.explain(error)) }
        } catch is CancellationError {} catch {
            if !stopped() { onFailure?("The PDF could not be created. Try again.") }
        }
        return nil
    }

    static func resolveFileName(source: DocumentTextChange, pathExtension: String) async -> String {
        let text = source.text
        let fileURL = source.fileURL
        return await Task.detached(priority: .userInitiated) {
            ExportFileName.make(for: fileURL, source: text, pathExtension: pathExtension)
        }.value
    }

    static func countFailedImages(in webView: WKWebView) async -> Int {
        let script = """
        return Promise.all(
            Array.from(document.querySelectorAll('#preview-root img')).map((img) => {
                if (img.complete) return img.naturalWidth > 0 ? 0 : 1;
                return new Promise((resolve) => {
                    const done = () => resolve(img.naturalWidth > 0 ? 0 : 1);
                    img.addEventListener('load', done, { once: true });
                    img.addEventListener('error', done, { once: true });
                    setTimeout(done, 1500);
                });
            })
        ).then((counts) => counts.reduce((sum, count) => sum + count, 0));
        """
        return await (try? webView.callAsyncJavaScript(script, contentWorld: .page) as? NSNumber)?.intValue ?? 0
    }

    func presentPrint(_ data: Data, jobName: String, note: String, runID: UInt64) {
        let controller = UIPrintInteractionController.shared
        let info = UIPrintInfo.printInfo()
        info.outputType = .general
        info.jobName = jobName
        controller.printInfo = info
        controller.printingItem = data
        controller.present(animated: true) { [weak self] _, completed, error in
            guard let self else { return }
            if self.runID == runID {
                isRunning = false
                status = nil
            }
            if let error {
                onFailure?(error.localizedDescription)
                return
            }
            if completed, !note.isEmpty { onNote?(note) }
        }
    }

    static func explain(_ reason: String) -> String {
        switch reason {
        case "cancelled": "The export was cancelled."
        case "timeout": "The preview took too long to prepare. Try again."
        case "stale-or-missing-render": "The preview was not ready to export. Try again."
        case "invalidated", "web-content-terminated": "The export was interrupted. Try again."
        default: "The export could not be completed. Try again."
        }
    }

    static func explain(_ error: ExportPDFCaptureError) -> String {
        switch error {
        case .invalidated, .webContentProcessTerminated: "The export was interrupted. Try again."
        case .geometryUnstable: "The page layout did not settle. Try again."
        case .oversizeAtomicBox: "A diagram, image, or formula is taller than one PDF page."
        case .oversizeCaptureArea: "A page is too large to export as PDF."
        case .breakCrossesPositionedContent: "A page break would cut through content that cannot be split."
        case .pageCountMismatch: "The PDF pages did not match the layout. Try again."
        case .emptyDocument: "The PDF was empty."
        case .captureFailed: "The PDF could not be created. Try again."
        }
    }
}

/// Gives the offscreen web view a real size. PDF measurement refuses a zero frame.
@MainActor
private final class IOSExportPreviewHost {
    private let webView: WKWebView
    private var window: UIWindow?

    init(webView: WKWebView, windowScene: UIWindowScene?) {
        self.webView = webView
        let frame = CGRect(x: 0, y: 0, width: 800, height: 1100)
        webView.frame = frame
        guard let scene = windowScene ?? UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState != .unattached }) else { return }
        let hostWindow = UIWindow(windowScene: scene)
        hostWindow.frame = frame
        let root = UIViewController()
        hostWindow.rootViewController = root
        hostWindow.windowLevel = .normal - 1
        hostWindow.alpha = 0
        hostWindow.isHidden = false
        root.view.addSubview(webView)
        webView.frame = root.view.bounds
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        window = hostWindow
    }

    func remove() {
        webView.removeFromSuperview()
        window?.isHidden = true
        window = nil
    }
}
