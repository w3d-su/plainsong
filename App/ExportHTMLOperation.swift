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

    var progressNoun: String {
        switch self {
        case .html: "HTML"
        case .pdf: "PDF"
        case .print: "Print"
        }
    }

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

struct ExportHTMLOperationSnapshot {
    let operationID: UInt64
    private(set) weak var session: DocumentSession?
    let textChange: DocumentTextChange
    let stateURL: URL?
    let workspaceRootURL: URL?
    private(set) weak var workspaceAccess: SecurityScopedResourceAccess?
    let theme: ExportHTMLTheme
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

struct ExportHTMLDestinationRequest: Equatable {
    let defaultFileName: String
    let directoryURL: URL?
    var allowedExtension: String = "html"

    var accessibilityLabel: String {
        "Export as \(allowedExtension == "pdf" ? "PDF" : "HTML"). Choose a destination for \(defaultFileName)."
    }
}

enum ExportHTMLStopReason: Error, Equatable {
    case cancelled, superseded, documentChanged, workspaceChanged
    case untitledDocument, unprovenDocumentOwnership, recoveryStoresUnavailable, pendingEditorSource
    case renderFailed(reason: String)
    case captureFailed(ExportPDFCaptureError)
    case destinationRefused(ExportArtifactFailure)
}

enum ExportHTMLOperationResult: Equatable {
    case stopped(ExportHTMLStopReason)
    case written(ExportArtifactWriteOutcome)
    case exported(ExportArtifactCommit, omittedImageCount: Int, shrunkPages: [ExportPDFShrunkPage] = [])
    case printed
}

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
    var websiteDataStoreProvider: (@MainActor () -> WKWebsiteDataStore)?
    var savePanelPresenter: (@MainActor (NSSavePanel, NSWindow) async -> URL?)?
    var announcementPoster: (@MainActor (String) -> Void)?
    var panelWindowProvider: (@MainActor () -> NSWindow?)?
    weak var offscreenController: PreviewController?
    var destinationChooser: (@MainActor (ExportHTMLDestinationRequest) async -> URL?)?
    var injectedWriteOutcome: ExportArtifactWriteOutcome?
    var didInspectDestination: (@MainActor () async -> Void)?
    var didPrepareArtifact: (@MainActor () async -> Void)?
    var didFinishOperation: (@MainActor (UInt64, ExportHTMLOperationResult) -> Void)?
    var printOperationRunner: (@MainActor (NSPrintOperation, NSWindow) async -> Bool)?
    var printInfoProvider: (@MainActor () -> NSPrintInfo)?
    var lastPrintInfo: NSPrintInfo?
    var printDocumentObserver: (@MainActor (PDFDocument) -> Void)?
    var printPanelSuppressedForTesting = false
    weak var printHostWindow: NSWindow?
    var printCompletions: [ObjectIdentifier: ExportPrintCompletion] = [:]
}

private final class ExportHTMLActiveTaskBox: @unchecked Sendable {
    var task: Task<Void, Never>?
    deinit { task?.cancel() }
}

enum ExportHTMLStatus: Equatable {
    case exporting(operationID: UInt64, fileName: String, product: ExportCommandProduct)
    case notice(ExportHTMLNotice)
}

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
    let revealURL: URL?

    var accessibilityLabel: String {
        "\(severity.spokenPrefix): \(title). \(message)"
    }

    var accessibilityIdentifier: String {
        ExportHTMLAccessibility.notice(group)
    }
}

enum ExportHTMLAccessibility {
    static let command = "export-html-command"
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
