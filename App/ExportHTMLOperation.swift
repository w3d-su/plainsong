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
    let defaultFileName: String, directoryURL: URL?; var allowedExtension = "html"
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
    var task: Task<Void, Never>?; deinit { task?.cancel() }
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

private typealias NoticeGroup = ExportHTMLNoticeGroup

enum ExportHTMLNoticeMapper {
    static let failureTitle = "Could Not Export as HTML", nothingWritten = "Nothing was written."
    private static let retry = "Try again."
    private static let resourceReasons: Set<String> = [
        "invalid-export-resources", "invalid-finalization", "resources-changed", "image-undecoded", "html-too-large",
    ]
    private static let pathStr: @Sendable (URL) -> String = { $0.path(percentEncoded: false) }
    private static let posix: @Sendable (Int32) -> String = { "\(String(cString: strerror($0))), error \($0)" }

    static func failureTitle(for product: ExportProduct) -> String {
        product == .html ? failureTitle : product == .pdf ? "Could Not Export as PDF" : "Could Not Print"
    }

    static func notice(
        for result: ExportRes, operationID opID: UInt64, product: ExportProduct = .html
    ) -> ExportHTMLNotice? {
        switch result {
        case .stopped(.cancelled), .stopped(.superseded), .printed,
             .written(.notCommitted(.cancelled)), .stopped(.destinationRefused(.cancelled)): nil
        case let .stopped(reason): stopped(reason, operationID: opID, product: product)
        case let .written(.notCommitted(failure)): notCommitted(failure, operationID: opID, product: product)
        case let .written(.indeterminate(write)): indeterminate(write, operationID: opID, product: product)
        case let .exported(cm, om, sh):
            exported(cm, omittedImageCount: om, shrunkPages: sh, operationID: opID, product: product)
        case let .written(.committed(cm)):
            exported(cm, omittedImageCount: 0, shrunkPages: [], operationID: opID, product: product)
        }
    }

    static func exported(
        _ commit: ExportArtifactCommit, omittedImageCount: Int,
        shrunkPages: [ExportPDFShrunkPage] = [], operationID: UInt64, product: ExportProduct = .html
    ) -> ExportHTMLNotice {
        let dir = pathStr(commit.selectedURL.deletingLastPathComponent())
        var msg = "“\(commit.selectedURL.lastPathComponent)” was exported to \(dir)."
        if omittedImageCount > 0 {
            let lead = omittedImageCount == 1
                ? "1 image couldn’t be embedded and was replaced by a placeholder with its description."
                : "\(omittedImageCount) images couldn’t be embedded and were replaced by placeholders "
                + "with their descriptions."
            msg += " \(lead) Only local PNG, JPEG, GIF, or WebP images up to 10 MB are embedded; "
                + "remote images are never downloaded."
        }
        msg += shrunkPagesDetail(shrunkPages); let fmt = product == .pdf ? "PDF" : "HTML"
        let group: NoticeGroup = omittedImageCount > 0 ? .exportedWithPlaceholders
            : !shrunkPages.isEmpty ? .exportedWithShrunkPages : .exported
        let title = group == .exportedWithPlaceholders ? "Exported as \(fmt) with Image Placeholders"
            : group == .exportedWithShrunkPages ? "Exported as PDF with Shrunk Pages" : "Exported as \(fmt)"
        return ExportHTMLNotice(operationID: operationID, group: group,
                                severity: group == .exported ? .success : .warning, title: title, message: msg,
                                revealURL: commit.selectedURL)
    }

    static func stopped(
        _ reason: ExportStop, operationID: UInt64, product: ExportProduct = .html
    ) -> ExportHTMLNotice? {
        let isPrint = product == .print; let pair: (NoticeGroup, String)
        switch reason {
        case .cancelled, .superseded, .destinationRefused(.cancelled): return nil
        case let .destinationRefused(err): return notCommitted(err, operationID: operationID, product: product)
        case .untitledDocument, .unprovenDocumentOwnership:
            let verb = product == .html ? "export it as HTML" : product == .pdf ? "export it as PDF" : "print it"
            pair = (.saveDocumentFirst, "Save the document first, then \(verb). "
                + "Plainsong can’t check an export destination against an unsaved or recovered document.")
        case .recoveryStoresUnavailable:
            pair = (.recoveryUnavailable, "Plainsong couldn’t load its workspace recovery records, "
                + "so it can’t confirm that a destination is safe to write.")
        case .documentChanged:
            let verb = isPrint ? "printed. Print" : "exported. Export"
            pair = (.documentChanged, "The document was edited, switched, moved, or closed while "
                + "it was being \(verb) again to include the latest version.")
        case .workspaceChanged:
            pair = (.workspaceChanged, "The workspace was closed or switched while the document was being "
                + "\(isPrint ? "printed" : "exported").")
        case let .captureFailed(err): pair = (.renderFailed, captureDetail(err, product: product))
        case .pendingEditorSource: pair = (.editorBusy, "The editor was still applying your latest typing. \(retry)")
        case let .renderFailed(msg): pair = renderDetail(msg, product: product)
        }
        let title = pair.0 == .saveDocumentFirst ? "Save the Document First" : failureTitle(for: product)
        return .init(operationID: operationID, group: pair.0, severity: .failure,
                     title: title, message: "\(nothingWritten) \(pair.1)", revealURL: nil)
    }

    // swiftlint:disable:next cyclomatic_complexity
    static func notCommitted(
        _ failure: ExportArtifactFailure, operationID: UInt64, product: ExportProduct = .html
    ) -> ExportHTMLNotice? {
        let pair: (NoticeGroup, String)? = switch failure {
        case .cancelled: nil
        case .destinationAlias:
            (.destinationAlias, "A file or folder there has the same name with different capitalization or accents, "
                + "the folder path is spelled differently on disk, or the file has another hard-link name. "
                + "Choose the existing name, or a different name.")
        case let .destinationUnreadable(code):
            (.destinationUnreadable, "The existing file can’t be read (\(posix(code))), "
                + "so it can’t be replaced safely. Choose a different name.")
        case .destinationAlreadyExists, .destinationIdentityChanged, .destinationMissing, .namespaceChanged:
            (.destinationChanged, "The destination changed while the document was being exported. \(retry)")
        case .ownedDestination:
            (.ownedDestination, "That file is open in Plainsong or reserved by it "
                + "(a document, a recovery copy, or a quarantined file). Choose another name.")
        case .symbolicLinkDestination, .symbolicLinkInParentPath, .nonRegularDestination:
            (.linkOrNonRegularDestination, "The destination, or a folder on its path, is a link or not a regular "
                + "file. Choose a different name or location.")
        case .unsupportedVolumeSemantics, .stagingDirectoryOnDifferentDevice, .stagingDirectoryUnavailable,
             .stagingDirectoryInsideDestinationFolder:
            (.unsupportedLocation, "Plainsong can’t export safely to this location or volume. "
                + "Choose a folder on your Mac or in iCloud Drive.")
        case .volumeRootDestination:
            (.unsupportedLocation,
             "Plainsong can’t export to the top level of a drive. Choose a folder on the drive instead.")
        case .stagingNotPermitted, .publicationNotPermitted, .parentAuthorityUnavailable:
            (.permissionMissing, "Plainsong wasn’t given permission to write there. "
                + "Choose the location again in the Export panel.")
        case .coordinationFailed:
            (.coordinationFailed, "iCloud Drive didn’t allow the file to be written right now. Try again in a moment.")
        case .invalidDestinationURL, .unsupportedExtension:
            (.invalidName, "That name or location can’t be used for a \(product == .pdf ? "PDF" : "HTML") file. "
                + "Choose a name ending in .\(product == .pdf ? "pdf" : "html").")
        case let .stagingUnavailable(code): (.writeFailed, "Writing failed (\(posix(code))). Nothing was published.")
        case let .writeFailed(err): (.writeFailed, "Writing failed (\(writeErrorDesc(err))). Nothing was published.")
        }
        guard let (group, detail) = pair else { return nil }
        return .init(operationID: operationID, group: group, severity: .failure,
                     title: failureTitle(for: product), message: "\(nothingWritten) \(detail)", revealURL: nil)
    }

    // swiftlint:disable:next cyclomatic_complexity
    static func indeterminate(
        _ write: ExportArtifactIndeterminateWrite, operationID: UInt64, product: ExportProduct = .html
    ) -> ExportHTMLNotice {
        let noun = product == .pdf ? "exported PDF" : "exported HTML"
        let destLine = switch write.destinationState {
        case .holdsWriterBytes: "That file now holds the \(noun), but cleanup couldn’t be confirmed."
        case .provenUnchanged: "That file was not changed."
        case .unknown: "Plainsong can’t tell what that file now contains; check it before relying on it."
        }
        var lines = ["Plainsong couldn’t confirm the export to \(pathStr(write.selectedURL)).", destLine]
        let inspect = "It may be your data; inspect it before deleting anything."; var reveal: URL?
        switch write.residue {
        case .none: break
        case let .retained(url, .displacedOriginal):
            let extra = write.residueIsInPurgeableTemporaryFolder
                ? " This is a hidden temporary folder that macOS may clear, so recover the file now." : ""
            lines.append("Your original file is now at \(pathStr(url)).\(extra)"); reveal = url
        case let .retained(url, .writerBytes):
            lines.append("A copy of the \(noun) remains at \(pathStr(url))."); reveal = url
        case let .retained(url, .unknown):
            lines.append("An unexpected item remains at \(pathStr(url)). \(inspect)"); reveal = url
        case let .removalIndeterminate(url):
            lines.append("Plainsong couldn’t confirm whether \(pathStr(url)) was removed. \(inspect)"); reveal = url
        }
        if let stage = write.stagingURL, stage != write.residue.url {
            lines.append("Temporary file to inspect: \(pathStr(stage)).")
        }
        if let dir = write.itemReplacementDirectoryURL {
            lines.append("Temporary folder not proven removed: \(pathStr(dir))."); reveal = reveal ?? dir
        }
        if !write.unprovenDirectoryURLs.isEmpty {
            let paths = write.unprovenDirectoryURLs.map(pathStr).joined(separator: ", ")
            lines.append("Folders not proven removed: \(paths). "
                + "They may already have existed and may be shared — do not delete them.")
        }
        return ExportHTMLNotice(operationID: operationID, group: .indeterminate, severity: .failure,
                                title: "HTML Export Could Not Be Confirmed", message: lines.joined(separator: " "),
                                revealURL: reveal ?? write.selectedURL)
    }

    static func inchesDetail(_ points: CGFloat) -> String {
        let val = Double(points) / 72; return val.formatted(.number.precision(.fractionLength(val >= 10 ? 0 : 1)))
    }

    static func shrunkPagesDetail(_ shrunkPages: [ExportPDFShrunkPage]) -> String {
        guard !shrunkPages.isEmpty else { return "" }
        let percent = Int(((shrunkPages.map(\.scale).min() ?? 1) * 100).rounded(.down))
        let pct = percent == 0 ? "less than 1%" : "\(percent)%"
        let tail = "to fit the PDF page limit (200 inches wide). A line or table is very wide; "
            + "adding line breaks or splitting the table would make it readable."
        let nums = shrunkPages.prefix(3).map { String($0.pageNumber) }
        switch shrunkPages.count {
        case 1: return " Page \(nums[0]) was shrunk to \(pct) \(tail)"
        case 2: return " Pages \(nums[0]) and \(nums[1]) were shrunk (to as little as \(pct)) \(tail)"
        case 3: return " Pages \(nums[0]), \(nums[1]), and \(nums[2]) were shrunk (to as little as \(pct)) \(tail)"
        default:
            let rest = shrunkPages.count - 3, more = rest == 1 ? "1 other" : "\(rest) others"
            return " Pages \(nums[0]), \(nums[1]), \(nums[2]), and \(more) were shrunk (to as little as \(pct)) \(tail)"
        }
    }

    private static func renderDetail(_ reason: String, product: ExportProduct) -> (NoticeGroup, String) {
        if reason == "mdx-stale-or-error" {
            return (.mdxError, "The MDX document has a syntax error, so it can’t be exported. "
                + "Fix the error shown in the preview, then export again.")
        }
        if resourceReasons.contains(reason) {
            let tooLarge = (product == .html ? "The exported HTML exceeds the 64 MiB limit."
                : "This document is too large to \(product == .pdf ? "export as PDF" : "print") (64 MiB limit).")
                + " Reduce the document’s images or content, then try again."
            return (.resourceFailed, reason == "html-too-large" ? tooLarge
                : "The document’s images or fonts couldn’t be prepared for export. \(retry)")
        }
        return (.renderFailed, reason == "timeout"
            ? "The export took too long. \(retry)" : "The document couldn’t be rendered for export. \(retry)")
    }

    private static func captureDetail(_ error: ExportPDFCaptureError, product: ExportProduct) -> String {
        let isPrint = product == .print, noun = isPrint ? "the document for printing" : "the PDF"
        switch error {
        case .oversizeAtomicBox:
            let lim = isPrint ? "too tall to print (over 200 inches)" : "taller than a PDF page can hold (200 inches)"
            return "A diagram, image, or formula is \(lim). Shrink or split it, then try again."
        case .breakCrossesPositionedContent:
            let tgt = isPrint ? "the document can’t be split into printed pages" : "the PDF can’t be split into pages"
            return "An element with floating, sticky, or transformed styling sits where a page break is needed, "
                + "so \(tgt) safely. Remove that styling, then try again."
        case let .oversizeCaptureArea(wPts, hPts):
            let size = "\(inchesDetail(wPts)) × \(inchesDetail(hPts))"
            let act = isPrint ? "print" : "export as one PDF page", verb = isPrint ? "print" : "export"
            return "An element is too large to \(act) (about \(size) inches). "
                + "Split the table or make the image smaller, then \(verb) again."
        case .webContentProcessTerminated, .invalidated: return "The renderer stopped while preparing \(noun). \(retry)"
        case .geometryUnstable: return "The layout kept changing while preparing \(noun). \(retry)"
        case .pageCountMismatch:
            return "\(isPrint ? "Print" : "Export") failed because of an internal pagination error. "
                + "Please report this issue."
        case .captureFailed, .emptyDocument: return "The document couldn’t be rendered for export. \(retry)"
        }
    }

    // swiftlint:disable:next cyclomatic_complexity
    private static func writeErrorDesc(_ error: WSFSError) -> String {
        switch error {
        case .missing: "a file it needed was missing"
        case .symbolicLink: "a symbolic link was found on the path"
        case .notRegularFile: "an item on the path was not a regular file"
        case .unreadable: "an item could not be read"
        case .changedIdentity, .changedContent, .namespaceChanged, .unstable: "the destination changed during the write"
        case .durabilityFailed: "the data could not be flushed to disk"
        case .cleanupFailed: "temporary files could not be cleaned up"
        case .cancelled: "the write was cancelled"
        case .unsupportedVolume: "the volume does not support safe file replacement"
        case .insufficientSpace: "the disk is full"
        case .readOnlyVolume: "the disk is read-only"
        case .writeNotPermitted: "permission to write was denied"
        }
    }
}
