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
    case html, pdf, print

    var pathExtension: String {
        self == .html ? "html" : "pdf"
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
        self == .pdf ? "exported PDF" : "exported HTML"
    }
}

/// The built-in preview theme frozen into one export (`docs/export-gates.md` D3): `system`
/// is resolved to the appearance at invocation so the file never changes theme later.
enum ExportHTMLTheme: String, Equatable {
    case light, dark

    static func resolve(_ theme: PlainsongPreferences.PreviewTheme, appearance: NSAppearance) -> ExportHTMLTheme {
        switch theme {
        case .light: .light
        case .dark: .dark
        case .system: appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .dark : .light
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
    var allowedExtension: String = "html"

    var accessibilityLabel: String {
        "Export as \(allowedExtension == "pdf" ? "PDF" : "HTML"). Choose a destination for \(defaultFileName)."
    }
}

/// Why an operation ended before its bytes reached the one-shot writer. Nothing was written.
enum ExportHTMLStopReason: Error, Equatable {
    case cancelled, superseded, documentChanged, workspaceChanged
    case untitledDocument, unprovenDocumentOwnership, recoveryStoresUnavailable, pendingEditorSource
    /// The offscreen render or the D2 export barrier failed (for example `mdx-stale-or-error`).
    case renderFailed(reason: String)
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
    case exported(ExportArtifactCommit, omittedImageCount: Int, shrunkPages: [ExportPDFShrunkPage] = [])
    /// Print finished through AppKit. Plainsong wrote no file.
    case printed
}

/// App-owned bookkeeping for Export as HTML…: the monotonic operation counter, the one
/// active operation, and the seams hosted tests use instead of a real save panel.
struct ExportHTMLOperationRegistry {
    var lastOperationID: UInt64 = 0
    var activeOperationID: UInt64?
    var contextStopReason: ExportHTMLStopReason?
    private let activeTaskBox = ExportHTMLActiveTaskBox()
    var activeTask: Task<Void, Never>? {
        get { activeTaskBox.task }
        set { activeTaskBox.task = newValue }
    }

    weak var presentedPanel: NSSavePanel?
    var panelOperationID: UInt64?
    var windowCloseObserver: AnyCancellable?
    /// Installs networking configuration before the export controller constructs its web view.
    var websiteDataStoreProvider: (@MainActor () -> WKWebsiteDataStore)?
    var savePanelPresenter: (@MainActor (NSSavePanel, NSWindow) async -> URL?)?
    /// Observes spoken announcements in hosted tests without requiring VoiceOver.
    var announcementPoster: (@MainActor (String) -> Void)?
    var panelWindowProvider: (@MainActor () -> NSWindow?)?
    /// The current operation's dedicated offscreen controller (diagnostics and tests only).
    weak var offscreenController: PreviewController?
    /// Test seam: replaces the `NSSavePanel` sheet. Return `nil` to cancel.
    var destinationChooser: (@MainActor (ExportHTMLDestinationRequest) async -> URL?)?
    /// Test seam: injects a typed writer outcome without touching a destination.
    var injectedWriteOutcome: ExportArtifactWriteOutcome?
    /// Test seam: pause after the panel-approved identity is captured, before rendering.
    var didInspectDestination: (@MainActor () async -> Void)?
    var didPrepareArtifact: (@MainActor () async -> Void)?
    var didFinishOperation: (@MainActor (UInt64, ExportHTMLOperationResult) -> Void)?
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

private final class ExportHTMLActiveTaskBox: @unchecked Sendable {
    var task: Task<Void, Never>?
    deinit { task?.cancel() }
}

/// What the Export as HTML… status banner shows: progress with Cancel while the operation
/// renders and writes, then one result notice. Cancel and supersession are silent.
enum ExportHTMLStatus: Equatable {
    case exporting(operationID: UInt64, fileName: String, product: ExportCommandProduct)
    case notice(ExportHTMLNotice)
}

/// How serious a notice is. The banner shows it as an SF Symbol plus a spoken word, never by
/// color alone (`docs/export-gates.md` E7).
enum ExportHTMLNoticeSeverity: String, Equatable {
    case success, warning, failure

    var spokenPrefix: String {
        switch self {
        case .success: "Done"
        case .warning: "Warning"
        case .failure: "Error"
        }
    }

    var systemImage: String {
        switch self {
        case .success: "checkmark.circle"
        case .warning: "exclamationmark.triangle"
        case .failure: "xmark.octagon"
        }
    }
}

/// The message groups of handoff 12's feedback table. Each has its own accessibility
/// identifier so hosted tests and UI automation can tell them apart.
enum ExportHTMLNoticeGroup: String, CaseIterable, Equatable {
    case exported, exportedWithPlaceholders, exportedWithShrunkPages
    case destinationAlias, destinationUnreadable, destinationChanged, ownedDestination
    case linkOrNonRegularDestination, unsupportedLocation, permissionMissing
    case coordinationFailed, invalidName, writeFailed
    case saveDocumentFirst, recoveryUnavailable, documentChanged, workspaceChanged
    case editorBusy, renderFailed, resourceFailed, mdxError, indeterminate
}

struct ExportHTMLNotice: Equatable {
    let operationID: UInt64
    let group: ExportHTMLNoticeGroup
    let severity: ExportHTMLNoticeSeverity
    let title: String
    let message: String
    /// The item Reveal in Finder selects, when there is one worth recovering or opening.
    let revealURL: URL?

    /// The banner's spoken label: severity word, title, and the full message with every path.
    var accessibilityLabel: String {
        "\(severity.spokenPrefix): \(title). \(message)"
    }

    var accessibilityIdentifier: String {
        ExportHTMLAccessibility.notice(group)
    }
}

enum ExportHTMLAccessibility {
    static let command = "export-html-command"
    /// NSSavePanel exposes the system identifier even after setAccessibilityIdentifier.
    static let savePanel = "save-panel"
    static let progress = "export-html-progress"
    static let cancel = "export-html-cancel"
    static let dismiss = "export-html-dismiss"
    static let reveal = "export-html-reveal"

    static func notice(_ group: ExportHTMLNoticeGroup) -> String {
        "export-html-notice-\(group.rawValue)"
    }

    static func progressLabel(fileName: String, product: ExportCommandProduct = .html) -> String {
        switch product {
        case .html: "Exporting \(fileName) as HTML. Cancel to stop the export."
        case .pdf: "Exporting \(fileName) as PDF. Cancel to stop the export."
        case .print: "Printing \(fileName). Cancel to stop printing."
        }
    }
}

enum ExportPDFAccessibility {
    static let command = "export-pdf-command"
    static let printCommand = "export-print-command"
}
