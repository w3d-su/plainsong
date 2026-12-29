import AppKit
import Combine
import Foundation
import MarkdownCore
import PDFKit
import PreviewKit
import WebKit
import WorkspaceKit

enum ExportCommandProduct: Equatable {
    case html, pdf, print
    var pathExtension: String {
        self == .html ? "html" : "pdf"
    }
}

enum ExportHTMLTheme: String, Equatable {
    case light, dark
    static func resolve(_ theme: PlainsongPreferences.PreviewTheme, appearance: NSAppearance) -> ExportHTMLTheme {
        theme == .light ? .light : theme == .dark ? .dark
            : (appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .dark : .light)
    }
}

struct ExportHTMLOperationSnapshot {
    let operationID: UInt64, textChange: DocumentTextChange, stateURL: URL?, workspaceRootURL: URL?
    let theme: ExportHTMLTheme, lineBreaks: PreviewLineBreaks, product: ExportProduct
    let requiresWindow: Bool, defaultFileName: String, defaultDirectoryURL: URL?
    private(set) weak var session: DocumentSession?, workspaceAccess: SecurityScopedResourceAccess?, window: NSWindow?

    @MainActor init(
        operationID: UInt64, session: DocumentSession, stateURL: URL?, workspaceRootURL: URL?,
        workspaceAccess: SecurityScopedResourceAccess?, theme: ExportHTMLTheme,
        lineBreaks: PreviewLineBreaks = .standard, product: ExportProduct = .html, window: NSWindow? = nil
    ) {
        self.operationID = operationID; self.session = session; textChange = session.currentTextChange
        self.stateURL = stateURL; self.workspaceRootURL = workspaceRootURL; self.workspaceAccess = workspaceAccess
        self.theme = theme; self.lineBreaks = lineBreaks; self.product = product; self.window = window
        requiresWindow = window != nil; defaultDirectoryURL = session.fileURL?.deletingLastPathComponent()
        defaultFileName = ExportFileName.make(for: session.fileURL, pathExtension: product == .html ? "html" : "pdf")
    }
}

struct ExportHTMLDestinationRequest: Equatable {
    let defaultFileName: String, directoryURL: URL?
    var allowedExtension: String = "html"
    var accessibilityLabel: String {
        "Export as \(allowedExtension == "pdf" ? "PDF" : "HTML"). Choose a destination for \(defaultFileName)."
    }
}

enum ExportHTMLStopReason: Error, Equatable {
    case cancelled, superseded, documentChanged, workspaceChanged, untitledDocument, unprovenDocumentOwnership
    case recoveryStoresUnavailable, pendingEditorSource, renderFailed(reason: String)
    case captureFailed(ExportPDFCaptureError), destinationRefused(ExportArtifactFailure)
}

enum ExportHTMLOperationResult: Equatable {
    case stopped(ExportStop), written(ExportArtifactWriteOutcome), printed
    case exported(ExportArtifactCommit, omittedImageCount: Int, shrunkPages: [ExportPDFShrunkPage] = [])
}

struct ExportHTMLOperationRegistry {
    var lastOperationID: UInt64 = 0, activeOperationID: UInt64?, contextStopReason: ExportStop?
    private let activeTaskBox = ExportHTMLActiveTaskBox()
    var activeTask: Task<Void, Never>? {
        get { activeTaskBox.task } set { activeTaskBox.task = newValue }
    }

    weak var presentedPanel: NSSavePanel?, offscreenController: PreviewController?, printHostWindow: NSWindow?
    var panelOperationID: UInt64?, windowCloseObserver: AnyCancellable?, lastPrintInfo: NSPrintInfo?
    var injectedWriteOutcome: ExportArtifactWriteOutcome?, printPanelSuppressedForTesting = false
    var websiteDataStoreProvider: (@MainActor () -> WKWebsiteDataStore)?
    var savePanelPresenter: (@MainActor (NSSavePanel, NSWindow) async -> URL?)?
    var announcementPoster: (@MainActor (String) -> Void)?, panelWindowProvider: (@MainActor () -> NSWindow?)?
    var destinationChooser: (@MainActor (ExportHTMLDestinationRequest) async -> URL?)?
    var didInspectDestination: (@MainActor () async -> Void)?, didPrepareArtifact: (@MainActor () async -> Void)?
    var didFinishOperation: (@MainActor (UInt64, ExportRes) -> Void)?
    var printOperationRunner: (@MainActor (NSPrintOperation, NSWindow) async -> Bool)?
    var printInfoProvider: (@MainActor () -> NSPrintInfo)?, printDocumentObserver: (@MainActor (PDFDocument) -> Void)?
    var printCompletions: [ObjectIdentifier: ExportPrintCompletion] = [:]
}

private final class ExportHTMLActiveTaskBox: @unchecked Sendable {
    var task: Task<Void, Never>?
    deinit { task?.cancel() }
}

enum ExportHTMLStatus: Equatable {
    case exporting(operationID: UInt64, fileName: String, product: ExportProduct), notice(ExportHTMLNotice)
}

enum ExportHTMLNoticeSeverity: String, Equatable {
    case success, warning, failure
    var display: (prefix: String, icon: String) {
        self == .success ? ("Done", "checkmark.circle")
            : self == .warning ? ("Warning", "exclamationmark.triangle") : ("Error", "xmark.octagon")
    }
}

enum ExportHTMLNoticeGroup: String, CaseIterable, Equatable {
    case exported, exportedWithPlaceholders, exportedWithShrunkPages, destinationAlias, destinationUnreadable
    case destinationChanged, ownedDestination, linkOrNonRegularDestination, unsupportedLocation, permissionMissing
    case coordinationFailed, invalidName, writeFailed, saveDocumentFirst, recoveryUnavailable, documentChanged
    case workspaceChanged, editorBusy, renderFailed, resourceFailed, mdxError, indeterminate
}

struct ExportHTMLNotice: Equatable {
    let operationID: UInt64, group: ExportHTMLNoticeGroup, severity: ExportHTMLNoticeSeverity
    let title: String, message: String, revealURL: URL?
    var accessibilityLabel: String {
        "\(severity.display.prefix): \(title). \(message)"
    }

    var accessibilityIdentifier: String {
        ExportHTMLAccessibility.notice(group)
    }
}

enum ExportHTMLAccessibility {
    static let command = "export-html-command", savePanel = "save-panel", progress = "export-html-progress"
    static let cancel = "export-html-cancel", dismiss = "export-html-dismiss", reveal = "export-html-reveal"
    static func notice(_ group: ExportHTMLNoticeGroup) -> String {
        "export-html-notice-\(group.rawValue)"
    }

    static func progressLabel(fileName: String, product: ExportProduct = .html) -> String {
        product == .print ? "Printing \(fileName). Cancel to stop printing."
            : "Exporting \(fileName) as \(product == .pdf ? "PDF" : "HTML"). Cancel to stop the export."
    }
}

enum ExportPDFAccessibility { static let command = "export-pdf-command", printCommand = "export-print-command" }
