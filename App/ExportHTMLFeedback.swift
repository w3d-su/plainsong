import AppKit
import Foundation
import PreviewKit
import WorkspaceKit

private struct ExportNoticeDescriptor {
    let group: ExportHTMLNoticeGroup
    let severity: ExportHTMLNoticeSeverity
    let title: String
    let detail: String
}

/// Maps every operation result to its user-visible notice (`nil` for a silent result).
enum ExportHTMLNoticeMapper {
    static let failureTitle = "Could Not Export as HTML"
    static let nothingWritten = "Nothing was written."

    static func failureTitle(for product: ExportCommandProduct) -> String {
        switch product {
        case .html: failureTitle
        case .pdf: "Could Not Export as PDF"
        case .print: "Could Not Print"
        }
    }

    static func notice(
        for result: ExportHTMLOperationResult, operationID: UInt64, product: ExportCommandProduct = .html
    ) -> ExportHTMLNotice? {
        switch result {
        case .stopped(.cancelled), .stopped(.superseded), .printed,
             .written(.notCommitted(.cancelled)), .stopped(.destinationRefused(.cancelled)):
            nil
        case let .stopped(reason):
            stopped(reason, operationID: operationID, product: product)
        case let .written(.notCommitted(failure)):
            notCommitted(failure, operationID: operationID, product: product)
        case let .written(.indeterminate(write)):
            indeterminate(write, operationID: operationID, product: product)
        case let .exported(commit, omittedImageCount, shrunkPages):
            exported(
                commit, omittedImageCount: omittedImageCount, shrunkPages: shrunkPages,
                operationID: operationID, product: product
            )
        case let .written(.committed(commit)):
            exported(commit, omittedImageCount: 0, shrunkPages: [], operationID: operationID, product: product)
        }
    }

    static func exported(
        _ commit: ExportArtifactCommit, omittedImageCount: Int,
        shrunkPages: [ExportPDFShrunkPage] = [], operationID: UInt64, product: ExportCommandProduct = .html
    ) -> ExportHTMLNotice {
        let name = commit.selectedURL.lastPathComponent
        let folder = commit.selectedURL.deletingLastPathComponent().path(percentEncoded: false)
        var message = "“\(name)” was exported to \(folder)."
        if omittedImageCount > 0 {
            let plural = omittedImageCount == 1
                ? "1 image couldn’t be embedded and was replaced by a placeholder with its description."
                : "\(omittedImageCount) images couldn’t be embedded and were replaced by placeholders " +
                "with their descriptions."
            message += " \(plural) Only local PNG, JPEG, GIF, or WebP images up to 10 MB are embedded; " +
                "remote images are never downloaded."
        }
        message += shrunkPagesDetail(shrunkPages)
        let format = product == .pdf ? "PDF" : "HTML"
        let desc = if omittedImageCount > 0 {
            ExportNoticeDescriptor(
                group: .exportedWithPlaceholders, severity: .warning,
                title: "Exported as \(format) with Image Placeholders", detail: message
            )
        } else if !shrunkPages.isEmpty {
            ExportNoticeDescriptor(
                group: .exportedWithShrunkPages, severity: .warning,
                title: "Exported as PDF with Shrunk Pages", detail: message
            )
        } else {
            ExportNoticeDescriptor(
                group: .exported, severity: .success, title: "Exported as \(format)", detail: message
            )
        }
        return ExportHTMLNotice(
            operationID: operationID, group: desc.group, severity: desc.severity,
            title: desc.title, message: desc.detail, revealURL: commit.selectedURL
        )
    }

    static func stopped(
        _ reason: ExportHTMLStopReason, operationID: UInt64, product: ExportCommandProduct = .html
    ) -> ExportHTMLNotice? {
        switch reason {
        case .cancelled, .superseded, .destinationRefused(.cancelled):
            return nil
        case let .destinationRefused(failure):
            return notCommitted(failure, operationID: operationID, product: product)
        default:
            let desc = stoppedDescriptor(reason, product: product)
            return ExportHTMLNotice(
                operationID: operationID, group: desc.group, severity: .failure,
                title: desc.title, message: "\(nothingWritten) \(desc.detail)", revealURL: nil
            )
        }
    }

    private static func stoppedDescriptor(
        _ reason: ExportHTMLStopReason, product: ExportCommandProduct
    ) -> ExportNoticeDescriptor {
        let isPrint = product == .print
        let title = failureTitle(for: product)
        switch reason {
        case .untitledDocument, .unprovenDocumentOwnership:
            return ExportNoticeDescriptor(
                group: .saveDocumentFirst, severity: .failure, title: "Save the Document First",
                detail: "Save the document first, then \(product.saveFirstVerb). " +
                    "Plainsong can’t check an export destination against an unsaved or recovered document."
            )
        case .recoveryStoresUnavailable:
            return ExportNoticeDescriptor(
                group: .recoveryUnavailable, severity: .failure, title: title,
                detail: "Plainsong couldn’t load its workspace recovery records, " +
                    "so it can’t confirm that a destination is safe to write."
            )
        case .documentChanged:
            let verb = isPrint ? "printed. Print" : "exported. Export"
            return ExportNoticeDescriptor(
                group: .documentChanged, severity: .failure, title: title,
                detail: "The document was edited, switched, moved, or closed while it was being \(verb) " +
                    "again to include the latest version."
            )
        case .workspaceChanged:
            let action = isPrint ? "printed" : "exported"
            return ExportNoticeDescriptor(
                group: .workspaceChanged, severity: .failure, title: title,
                detail: "The workspace was closed or switched while the document was being \(action)."
            )
        case let .captureFailed(error):
            return ExportNoticeDescriptor(
                group: .renderFailed, severity: .failure, title: title, detail: captureDetail(error, product: product)
            )
        case .pendingEditorSource:
            return ExportNoticeDescriptor(
                group: .editorBusy, severity: .failure, title: title,
                detail: "The editor was still applying your latest typing. Try again."
            )
        case let .renderFailed(reason):
            return renderFailureDescriptor(reason, title: title, product: product)
        case .cancelled, .superseded, .destinationRefused:
            return ExportNoticeDescriptor(group: .renderFailed, severity: .failure, title: title, detail: "")
        }
    }

    private static func renderFailureDescriptor(
        _ reason: String, title: String, product: ExportCommandProduct
    ) -> ExportNoticeDescriptor {
        let resourceReasons = [
            "invalid-export-resources", "invalid-finalization",
            "resources-changed", "image-undecoded", "html-too-large",
        ]
        if reason == "mdx-stale-or-error" {
            return ExportNoticeDescriptor(
                group: .mdxError, severity: .failure, title: title,
                detail: "The MDX document has a syntax error, so it can’t be exported. " +
                    "Fix the error shown in the preview, then export again."
            )
        }
        if resourceReasons.contains(reason) {
            let detail = reason == "html-too-large"
                ? tooLargeDetail(for: product)
                : "The document’s images or fonts couldn’t be prepared for export. Try again."
            return ExportNoticeDescriptor(group: .resourceFailed, severity: .failure, title: title, detail: detail)
        }
        let detail = reason == "timeout"
            ? "The export took too long. Try again."
            : "The document couldn’t be rendered for export. Try again."
        return ExportNoticeDescriptor(group: .renderFailed, severity: .failure, title: title, detail: detail)
    }

    static func notCommitted(
        _ failure: ExportArtifactFailure, operationID: UInt64, product: ExportCommandProduct = .html
    ) -> ExportHTMLNotice? {
        guard let (group, detail) = notCommittedDetail(failure, product: product) else { return nil }
        return ExportHTMLNotice(
            operationID: operationID, group: group, severity: .failure,
            title: failureTitle(for: product), message: "\(nothingWritten) \(detail)", revealURL: nil
        )
    }

    // swiftlint:disable:next cyclomatic_complexity
    static func notCommittedDetail(
        _ failure: ExportArtifactFailure, product: ExportCommandProduct = .html
    ) -> (ExportHTMLNoticeGroup, String)? {
        switch failure {
        case .cancelled: nil
        case .destinationAlias:
            (.destinationAlias, "A file or folder there has the same name with different capitalization or accents, " +
                "the folder path is spelled differently on disk, or the file has another hard-link name. " +
                "Choose the existing name, or a different name.")
        case let .destinationUnreadable(code):
            (.destinationUnreadable, "The existing file can’t be read (\(posixDescription(code))), " +
                "so it can’t be replaced safely. Choose a different name.")
        case .destinationAlreadyExists, .destinationIdentityChanged, .destinationMissing, .namespaceChanged:
            (.destinationChanged, "The destination changed while the document was being exported. Try again.")
        case .ownedDestination:
            (.ownedDestination, "That file is open in Plainsong or reserved by it " +
                "(a document, a recovery copy, or a quarantined file). Choose another name.")
        case .symbolicLinkDestination, .symbolicLinkInParentPath, .nonRegularDestination:
            (
                .linkOrNonRegularDestination,
                "The destination, or a folder on its path, is a link or not a regular file. " +
                    "Choose a different name or location."
            )
        case .unsupportedVolumeSemantics, .stagingDirectoryOnDifferentDevice, .stagingDirectoryUnavailable,
             .stagingDirectoryInsideDestinationFolder:
            (.unsupportedLocation, "Plainsong can’t export safely to this location or volume. " +
                "Choose a folder on your Mac or in iCloud Drive.")
        case .volumeRootDestination:
            (
                .unsupportedLocation,
                "Plainsong can’t export to the top level of a drive. Choose a folder on the drive instead."
            )
        case .stagingNotPermitted, .publicationNotPermitted, .parentAuthorityUnavailable:
            (.permissionMissing, "Plainsong wasn’t given permission to write there. " +
                "Choose the location again in the Export panel.")
        case .coordinationFailed:
            (.coordinationFailed, "iCloud Drive didn’t allow the file to be written right now. Try again in a moment.")
        case .invalidDestinationURL, .unsupportedExtension:
            (
                .invalidName,
                "That name or location can’t be used for \(product == .pdf ? "a PDF" : "an HTML") file. " +
                    "Choose a name ending in .\(product == .pdf ? "pdf" : "html")."
            )
        case let .stagingUnavailable(code):
            (.writeFailed, "Writing failed (\(posixDescription(code))). Nothing was published.")
        case let .writeFailed(error):
            (.writeFailed, "Writing failed (\(writeErrorDescription(error))). Nothing was published.")
        }
    }
}

extension ExportHTMLNoticeMapper {
    static func indeterminate(
        _ write: ExportArtifactIndeterminateWrite, operationID: UInt64, product: ExportCommandProduct = .html
    ) -> ExportHTMLNotice {
        var lines = ["Plainsong couldn’t confirm the export to \(path(write.selectedURL))."]
        switch write.destinationState {
        case .holdsWriterBytes:
            lines.append("That file now holds the \(product.artifactNoun), but cleanup couldn’t be confirmed.")
        case .provenUnchanged:
            lines.append("That file was not changed.")
        case .unknown:
            lines.append("Plainsong can’t tell what that file now contains; check it before relying on it.")
        }
        var revealURL = appendIndeterminateResidue(write, product: product, to: &lines)
        if let stagingURL = write.stagingURL, stagingURL != write.residue.url {
            lines.append("Temporary file to inspect: \(path(stagingURL)).")
        }
        if let dirURL = write.itemReplacementDirectoryURL {
            lines.append("Temporary folder not proven removed: \(path(dirURL)).")
            revealURL = revealURL ?? dirURL
        }
        if !write.unprovenDirectoryURLs.isEmpty {
            let paths = write.unprovenDirectoryURLs.map(path).joined(separator: ", ")
            lines.append(
                "Folders not proven removed: \(paths). " +
                    "They may already have existed and may be shared — do not delete them."
            )
        }
        return ExportHTMLNotice(
            operationID: operationID, group: .indeterminate, severity: .failure,
            title: "\(product.progressNoun) Export Could Not Be Confirmed",
            message: lines.joined(separator: " "), revealURL: revealURL ?? write.selectedURL
        )
    }

    private static func appendIndeterminateResidue(
        _ write: ExportArtifactIndeterminateWrite, product: ExportCommandProduct, to lines: inout [String]
    ) -> URL? {
        switch write.residue {
        case .none: return nil
        case let .retained(url, .displacedOriginal):
            let extra = write.residueIsInPurgeableTemporaryFolder
                ? " This is a hidden temporary folder that macOS may clear, so recover the file now." : ""
            lines.append("Your original file is now at \(path(url)).\(extra)")
            return url
        case let .retained(url, .writerBytes):
            lines.append("A copy of the \(product.artifactNoun) remains at \(path(url)).")
            return url
        case let .retained(url, .unknown):
            lines.append(
                "An unexpected item remains at \(path(url)). It may be your data; inspect it before deleting anything."
            )
            return url
        case let .removalIndeterminate(url):
            lines.append(
                "Plainsong couldn’t confirm whether \(path(url)) was removed. " +
                    "It may be your data; inspect it before deleting anything."
            )
            return url
        }
    }

    /// Every `ExportPDFCaptureError` case gets an actionable, product-aware line; the
    /// oversize-atomic and positioned-content causes are named directly rather than
    /// hidden behind the generic render failure.
    static func captureDetail(_ error: ExportPDFCaptureError, product: ExportCommandProduct) -> String {
        let isPrint = product == .print
        switch error {
        case .oversizeAtomicBox:
            let limit = isPrint ? "to print (over 200 inches)" : "than a PDF page can hold (200 inches)"
            return "A diagram, image, or formula is too tall \(limit). Shrink or split it, then try again."
                .replacingOccurrences(of: "too tall than", with: "taller than")
        case .breakCrossesPositionedContent:
            let target = isPrint
                ? "the document can’t be split into printed pages" : "the PDF can’t be split into pages"
            return "An element with floating, sticky, or transformed styling sits where a page break is needed, " +
                "so \(target) safely. Remove that styling, then try again."
        case let .oversizeCaptureArea(widthPoints, heightPoints):
            let size = "\(inchesDetail(widthPoints)) × \(inchesDetail(heightPoints))"
            let action = isPrint
                ? "print (about \(size) inches). Split the table or make the image smaller, then print again."
                : "export as one PDF page (about \(size) inches). " +
                "Split the table or make the image smaller, then export again."
            return "An element is too large to \(action)"
        case .webContentProcessTerminated, .invalidated:
            let noun = isPrint ? "the document for printing" : "the PDF"
            return "The renderer stopped while preparing \(noun). Try again."
        case .geometryUnstable:
            let noun = isPrint ? "the document for printing" : "the PDF"
            return "The layout kept changing while preparing \(noun). Try again."
        case .pageCountMismatch:
            let verb = isPrint ? "Print" : "Export"
            return "\(verb) failed because of an internal pagination error. Please report this issue."
        case .captureFailed, .emptyDocument:
            return "The document couldn’t be rendered for export. Try again."
        }
    }

    /// Points rendered as inches for the capture-area message: locale-aware, whole
    /// numbers once the value reaches ten inches, one decimal below.
    static func inchesDetail(_ points: CGFloat) -> String {
        let value = Double(points) / 72
        return value.formatted(.number.precision(.fractionLength(value >= 10 ? 0 : 1)))
    }

    /// The 64 MiB serialization limit named for the actual product.
    static func tooLargeDetail(for product: ExportCommandProduct) -> String {
        let tail = "Reduce the document’s images or content, then try again."
        switch product {
        case .html: return "The exported HTML exceeds the 64 MiB limit. \(tail)"
        case .pdf: return "This document is too large to export as PDF (64 MiB limit). \(tail)"
        case .print: return "This document is too large to print (64 MiB limit). \(tail)"
        }
    }

    /// The C2 warning sentence: which pages had to shrink past the 200-inch user-space
    /// limit and the smallest factor used. Names up to three pages, then "N others".
    static func shrunkPagesDetail(_ shrunkPages: [ExportPDFShrunkPage]) -> String {
        guard !shrunkPages.isEmpty else { return "" }
        let percent = Int(((shrunkPages.map(\.scale).min() ?? 1) * 100).rounded(.down))
        let pct = percent == 0 ? "less than 1%" : "\(percent)%"
        let tail = "to fit the PDF page limit (200 inches wide). A line or table is very wide; " +
            "adding line breaks or splitting the table would make it readable."
        let nums = shrunkPages.prefix(3).map { String($0.pageNumber) }
        switch shrunkPages.count {
        case 1: return " Page \(nums[0]) was shrunk to \(pct) \(tail)"
        case 2: return " Pages \(nums[0]) and \(nums[1]) were shrunk (to as little as \(pct)) \(tail)"
        case 3: return " Pages \(nums[0]), \(nums[1]), and \(nums[2]) were shrunk (to as little as \(pct)) \(tail)"
        default:
            let rest = shrunkPages.count - 3
            let more = rest == 1 ? "1 other" : "\(rest) others"
            return " Pages \(nums[0]), \(nums[1]), \(nums[2]), and \(more) were shrunk (to as little as \(pct)) \(tail)"
        }
    }

    static func path(_ url: URL) -> String {
        url.path(percentEncoded: false)
    }

    static func posixDescription(_ code: Int32) -> String {
        "\(String(cString: strerror(code))), error \(code)"
    }

    // swiftlint:disable:next cyclomatic_complexity
    static func writeErrorDescription(_ error: WorkspaceAnchoredFileSystemError) -> String {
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
