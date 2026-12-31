import AppKit
import Combine
import Foundation
import MarkdownCore
import PDFKit
import PreviewKit
import WebKit
import WorkspaceKit

/// Which File-menu export the shared snapshot is running. HTML and PDF choose a
/// destination first; Print renders first because its panel paginates that render.
enum ExportCommandProduct: Equatable {
    case html
    case pdf
    case print

    var pathExtension: String {
        switch self {
        case .html: "html"
        case .pdf, .print: "pdf"
        }
    }

    var progressNoun: String {
        switch self {
        case .html: "HTML"
        case .pdf: "PDF"
        case .print: "Print"
        }
    }

    /// HTML keeps the original sentence so existing notices stay byte-identical.
    var saveFirstVerb: String {
        switch self {
        case .html: "export it as HTML"
        case .pdf: "export it as PDF"
        case .print: "print it"
        }
    }

    var artifactNoun: String {
        switch self {
        case .html, .print: "exported HTML"
        case .pdf: "exported PDF"
        }
    }
}

/// The built-in preview theme frozen into one export (`docs/export-gates.md` D3): `system`
/// is resolved to the appearance at invocation so the file never changes theme later.
enum ExportHTMLTheme: String, Equatable {
    case light
    case dark

    static func resolve(
        _ theme: PlainsongPreferences.PreviewTheme,
        appearance: NSAppearance
    ) -> ExportHTMLTheme {
        switch theme {
        case .light:
            .light
        case .dark:
            .dark
        case .system:
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .dark : .light
        }
    }
}

/// E1: the immutable snapshot one File › Export as HTML… operation captures at invocation.
///
/// `textChange` carries the exact source, file kind, per-document revision (`version`), and
/// the document URL from which PreviewKit derives the base directory against
/// `workspaceRootURL`, exactly as the visible preview does. The session and workspace
/// authority are held weakly so the operation never extends their lifetime; every fence
/// compares them by identity.
struct ExportHTMLOperationSnapshot {
    let operationID: UInt64
    private(set) weak var session: DocumentSession?
    let textChange: DocumentTextChange
    let stateURL: URL?
    let workspaceRootURL: URL?
    private(set) weak var workspaceAccess: SecurityScopedResourceAccess?
    let theme: ExportHTMLTheme
    /// The Preview setting at invocation, like `theme`: a later change does not reach this export.
    let lineBreaks: PreviewLineBreaks
    let product: ExportCommandProduct
    private(set) weak var window: NSWindow?
    let requiresWindow: Bool
    let defaultFileName: String
    let defaultDirectoryURL: URL?

    @MainActor
    init(
        operationID: UInt64,
        session: DocumentSession,
        stateURL: URL?,
        workspaceRootURL: URL?,
        workspaceAccess: SecurityScopedResourceAccess?,
        theme: ExportHTMLTheme,
        lineBreaks: PreviewLineBreaks = .standard,
        product: ExportCommandProduct = .html,
        window: NSWindow? = nil
    ) {
        self.operationID = operationID
        self.session = session
        textChange = session.currentTextChange
        self.stateURL = stateURL
        self.workspaceRootURL = workspaceRootURL
        self.workspaceAccess = workspaceAccess
        self.theme = theme
        self.lineBreaks = lineBreaks
        self.product = product
        self.window = window
        requiresWindow = window != nil
        defaultFileName = ExportFileName.make(for: session.fileURL, pathExtension: product.pathExtension)
        defaultDirectoryURL = session.fileURL?.deletingLastPathComponent()
    }
}

/// What the save panel (or the hosted-test seam that replaces it) is asked for.
struct ExportHTMLDestinationRequest: Equatable {
    let defaultFileName: String
    let directoryURL: URL?
    var allowedExtension: String

    init(defaultFileName: String, directoryURL: URL?, allowedExtension: String = "html") {
        self.defaultFileName = defaultFileName
        self.directoryURL = directoryURL
        self.allowedExtension = allowedExtension
    }

    var accessibilityLabel: String {
        let format = allowedExtension == "pdf" ? "PDF" : "HTML"
        return "Export as \(format). Choose a destination for \(defaultFileName)."
    }
}

/// Why an operation ended before its bytes reached the one-shot writer. Nothing was written.
enum ExportHTMLStopReason: Error, Equatable {
    /// The panel was cancelled, or the operation task was cancelled.
    case cancelled
    /// A newer Export as HTML… operation started.
    case superseded
    /// The document was edited, switched, renamed/moved, or closed.
    case documentChanged
    /// The workspace was switched or closed.
    case workspaceChanged
    /// No file-backed Markdown/MDX document was current at invocation.
    case untitledDocument
    case unprovenDocumentOwnership
    case recoveryStoresUnavailable
    /// The editor still had input waiting to synchronize into the document.
    case pendingEditorSource
    /// The offscreen render or the D2 export barrier failed (for example `mdx-stale-or-error`).
    case renderFailed(reason: String)
    /// Hard limits on the renderer's image traffic, including repeated requests.
    case imageRequestLimit
    case imageTransferLimit
    /// The PDF capture after the barrier failed with a typed cause.
    case captureFailed(ExportPDFCaptureError)
    /// `ExportArtifactWriter.inspectDestination` refused the panel URL before any write.
    case destinationRefused(ExportArtifactFailure)
}

enum ExportHTMLOperationResult: Equatable {
    case stopped(ExportHTMLStopReason)
    /// The writer ran; its typed committed / not-committed / indeterminate outcome.
    case written(ExportArtifactWriteOutcome)
    /// `shrunkPages` lists the PDF pages scaled down past the 200-inch user-space limit;
    /// a committed export with any still succeeds but warns instead of reporting success.
    case exported(
        ExportArtifactCommit,
        omittedImageCount: Int,
        shrunkPages: [ExportPDFShrunkPage] = []
    )
    /// Print finished through AppKit. Plainsong wrote no file.
    case printed
}

/// Start Foundation's first ubiquity query after inspection, on our own temporary
/// directory. Each export can stop waiting without cancelling another window's
/// preparation. The writer still checks the real destination at publication.
@MainActor
final class ExportCoordinationPreparation {
    static let shared = ExportCoordinationPreparation {
        let manager = FileManager.default
        _ = manager.isUbiquitousItem(at: manager.temporaryDirectory)
    }

    private var waiters: [UUID: AsyncStream<Void>.Continuation]? = [:]

    init(prepare: @escaping @Sendable () async -> Void) {
        Task.detached(priority: .utility) { [weak self] in
            await prepare()
            await self?.finish()
        }
    }

    func wait() async {
        guard waiters != nil, !Task.isCancelled else { return }
        // next() returns on either stream completion or cancellation of this waiter.
        let id = UUID()
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        waiters?[id] = continuation
        var iterator = stream.makeAsyncIterator()
        _ = await iterator.next()
        waiters?[id] = nil
    }

    private func finish() {
        let pending = waiters
        waiters = nil
        pending?.values.forEach { $0.finish() }
    }
}

/// App-owned bookkeeping for Export as HTML…: the monotonic operation counter, the one
/// active operation, and the seams hosted tests use instead of a real save panel.
@MainActor
final class ExportHTMLOperationRegistry {
    deinit {
        activeTask?.cancel()
        pdfWorker?.stop()
    }

    var lastOperationID: UInt64 = 0
    var activeOperationID: UInt64?
    var contextStopReason: ExportHTMLStopReason?
    var activeTask: Task<Void, Never>?
    weak var presentedPanel: NSSavePanel?
    var panelOperationID: UInt64?
    var windowCloseObserver: AnyCancellable?
    /// Installs networking configuration before the export controller constructs its web view.
    var websiteDataStoreProvider: (@MainActor () -> WKWebsiteDataStore)?
    /// Replaces only sheet presentation, after the real fresh panel has been configured.
    var savePanelPresenter: (@MainActor (NSSavePanel, NSWindow) async -> URL?)?
    /// Observes spoken announcements in hosted tests without requiring VoiceOver.
    var announcementPoster: (@MainActor (String) -> Void)?
    var panelWindowProvider: (@MainActor () -> NSWindow?)?
    /// The current operation's dedicated offscreen controller (diagnostics and tests only).
    weak var offscreenController: PreviewController?
    /// Reference controllers for tests that inspect WebKit or inject faults.
    var inspectPDFControllerInProcess = false
    var inspectHTMLControllerInProcess = false
    /// Both file commands return the PDF renderer's original WebKit timestamps.
    var pdfRenderTimingObserver: (@MainActor (PreviewRenderTiming) -> Void)?
    weak var pdfWorker: ExportPDFWorker?
    /// Test seam: replaces the `NSSavePanel` sheet. Return `nil` to cancel.
    var destinationChooser: (@MainActor (ExportHTMLDestinationRequest) async -> URL?)?
    /// Test seam: injects a typed writer outcome without touching a destination.
    var injectedWriteOutcome: ExportArtifactWriteOutcome?
    /// Test seam: pause after the panel-approved identity is captured, before rendering.
    var didInspectDestination: (@MainActor () async -> Void)?
    var didPrepareArtifact: (@MainActor () async -> Void)?
    var coordinationOverrideForTesting: ExportCoordinationPreparation?
    /// Test seam: observes every finished operation's typed result.
    var didFinishOperation: (@MainActor (UInt64, ExportHTMLOperationResult) -> Void)?
    /// Test seam: replaces the standard print panel. Return false for cancellation.
    var printOperationRunner: (@MainActor (NSPrintOperation, NSWindow) async -> Bool)?
    /// Test seam: the print info the real path copies (for job disposition / save URL).
    var printInfoProvider: (@MainActor () -> NSPrintInfo)?
    /// The print info the last completed print panel run used, so the next Print… keeps
    /// the paper size and orientation the user chose. Cancelled runs never write it, and
    /// `NSPrintInfo.shared` is never mutated.
    var lastPrintInfo: NSPrintInfo?
    /// Test seam: observes the captured `PDFDocument` just before its print operation is
    /// created, so hosted tests can assert the real content Print sends to PDFKit.
    var printDocumentObserver: (@MainActor (PDFDocument) -> Void)?
    /// Test seam: keeps the real runModal path but suppresses both panels so a hosted
    /// print job completes without user interaction.
    var printPanelSuppressedForTesting = false
    weak var printHostWindow: NSWindow?
    /// Retained until AppKit's `didRun` arrives — `NSPrintOperation` does not retain its
    /// delegate, so a completion must never dangle between `runModal` and the callback.
    var printCompletions: [ObjectIdentifier: ExportPrintCompletion] = [:]
}
