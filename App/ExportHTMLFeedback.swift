import Darwin
import Foundation
import PreviewKit
import WorkspaceKit

/// What the Export as HTML… status banner shows: progress with Cancel while the operation
/// renders and writes, then one result notice. Cancel and supersession are silent.
enum ExportHTMLStatus: Equatable {
    case exporting(operationID: UInt64, fileName: String, product: ExportCommandProduct)
    case notice(ExportHTMLNotice)
}

/// How serious a notice is. The banner shows it as an SF Symbol plus a spoken word, never by
/// color alone (`docs/export-gates.md` E7).
enum ExportHTMLNoticeSeverity: String, Equatable {
    case success
    case warning
    case failure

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
    case exported
    case exportedWithPlaceholders
    case exportedWithShrunkPages
    case destinationAlias
    case destinationUnreadable
    case destinationChanged
    case ownedDestination
    case linkOrNonRegularDestination
    case unsupportedLocation
    case permissionMissing
    case coordinationFailed
    case invalidName
    case writeFailed
    case saveDocumentFirst
    case recoveryUnavailable
    case documentChanged
    case workspaceChanged
    case editorBusy
    case renderFailed
    case resourceFailed
    case mdxError
    case indeterminate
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

/// Maps every operation result to its user-visible notice (`nil` for a silent result).
enum ExportHTMLNoticeMapper {
    static let failureTitle = "Could Not Export as HTML"
    static let nothingWritten = "Nothing was written."

    static func notice(
        for result: ExportHTMLOperationResult,
        operationID: UInt64,
        product: ExportCommandProduct = .html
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
            exported(
                commit, omittedImageCount: 0, shrunkPages: [],
                operationID: operationID, product: product
            )
        }
    }

    static func exported(
        _ commit: ExportArtifactCommit,
        omittedImageCount: Int,
        shrunkPages: [ExportPDFShrunkPage] = [],
        operationID: UInt64,
        product: ExportCommandProduct = .html
    ) -> ExportHTMLNotice {
        let name = commit.selectedURL.lastPathComponent
        let folder = commit.selectedURL.deletingLastPathComponent().path(percentEncoded: false)
        var message = "“\(name)” was exported to \(folder)."
        if omittedImageCount > 0 {
            message += omittedImageCount == 1
                ? " 1 image couldn’t be embedded and was replaced by a placeholder with its description."
                : " \(omittedImageCount) images couldn’t be embedded and were replaced by placeholders " +
                "with their descriptions."
            message += " Only local PNG, JPEG, GIF, or WebP images up to 10 MB are embedded; " +
                "remote images are never downloaded."
        }
        message += shrunkPagesDetail(shrunkPages)
        if omittedImageCount > 0 {
            return ExportHTMLNotice(
                operationID: operationID,
                group: .exportedWithPlaceholders,
                severity: .warning,
                title: product == .pdf
                    ? "Exported as PDF with Image Placeholders"
                    : "Exported as HTML with Image Placeholders",
                message: message,
                revealURL: commit.selectedURL
            )
        }
        guard shrunkPages.isEmpty else {
            return ExportHTMLNotice(
                operationID: operationID,
                group: .exportedWithShrunkPages,
                severity: .warning,
                title: "Exported as PDF with Shrunk Pages",
                message: message,
                revealURL: commit.selectedURL
            )
        }
        return ExportHTMLNotice(
            operationID: operationID,
            group: .exported,
            severity: .success,
            title: product == .pdf ? "Exported as PDF" : "Exported as HTML",
            message: message,
            revealURL: commit.selectedURL
        )
    }

    static func stopped(
        _ reason: ExportHTMLStopReason, operationID: UInt64, product: ExportCommandProduct = .html
    ) -> ExportHTMLNotice? {
        let (group, title, detail): (ExportHTMLNoticeGroup, String, String)
        switch reason {
        case .cancelled, .superseded, .destinationRefused(.cancelled):
            return nil
        case let .destinationRefused(failure):
            return notCommitted(failure, operationID: operationID, product: product)
        case .untitledDocument, .unprovenDocumentOwnership:
            (group, title, detail) = (
                .saveDocumentFirst,
                "Save the Document First",
                "Save the document first, then \(product.saveFirstVerb). Plainsong can’t check an export " +
                    "destination against an unsaved or recovered document."
            )
        case .recoveryStoresUnavailable:
            (group, title, detail) = (
                .recoveryUnavailable,
                failureTitle(for: product),
                "Plainsong couldn’t load its workspace recovery records, so it can’t confirm that a " +
                    "destination is safe to write."
            )
        case .documentChanged:
            (group, title, detail) = (
                .documentChanged,
                failureTitle(for: product),
                product == .print
                    ? "The document was edited, switched, moved, or closed while it was being printed. " +
                    "Print again to include the latest version."
                    : "The document was edited, switched, moved, or closed while it was being exported. " +
                    "Export again to include the latest version."
            )
        case .workspaceChanged:
            (group, title, detail) = (
                .workspaceChanged,
                failureTitle(for: product),
                product == .print
                    ? "The workspace was closed or switched while the document was being printed."
                    : "The workspace was closed or switched while the document was being exported."
            )
        case let .captureFailed(error):
            (group, title, detail) = (
                .renderFailed,
                failureTitle(for: product),
                Self.captureDetail(error, product: product)
            )
        case .pendingEditorSource:
            (group, title, detail) = (
                .editorBusy,
                failureTitle(for: product),
                "The editor was still applying your latest typing. Try again."
            )
        case .renderFailed(reason: "mdx-stale-or-error"):
            (group, title, detail) = (
                .mdxError,
                failureTitle(for: product),
                "The MDX document has a syntax error, so it can’t be exported. Fix the error shown in " +
                    "the preview, then export again."
            )
        case let .renderFailed(reason) where ["invalid-export-resources", "invalid-finalization",
                                              "resources-changed", "image-undecoded", "html-too-large"]
                 .contains(reason):
            (group, title, detail) = (
                .resourceFailed,
                failureTitle(for: product),
                reason == "html-too-large"
                    ? Self.tooLargeDetail(for: product)
                    : "The document’s images or fonts couldn’t be prepared for export. Try again."
            )
        case .renderFailed(reason: "timeout"):
            (group, title, detail) = (
                .renderFailed, failureTitle(for: product), "The export took too long. Try again."
            )
        case .renderFailed:
            (group, title, detail) = (
                .renderFailed,
                failureTitle(for: product),
                "The document couldn’t be rendered for export. Try again."
            )
        }
        return ExportHTMLNotice(
            operationID: operationID,
            group: group,
            severity: .failure,
            title: title,
            message: "\(nothingWritten) \(detail)",
            revealURL: nil
        )
    }

    static func notCommitted(
        _ failure: ExportArtifactFailure, operationID: UInt64, product: ExportCommandProduct = .html
    ) -> ExportHTMLNotice? {
        guard let (group, detail) = notCommittedDetail(failure, product: product) else { return nil }
        return ExportHTMLNotice(
            operationID: operationID,
            group: group,
            severity: .failure,
            title: failureTitle(for: product),
            message: "\(nothingWritten) \(detail)",
            revealURL: nil
        )
    }

    // swiftlint:disable:next cyclomatic_complexity
    static func notCommittedDetail(
        _ failure: ExportArtifactFailure, product: ExportCommandProduct = .html
    ) -> (ExportHTMLNoticeGroup, String)? {
        switch failure {
        case .cancelled:
            nil
        case .destinationAlias:
            (.destinationAlias, "A file or folder there has the same name with different capitalization or " +
                "accents, the folder path is spelled differently on disk, or the file has another " +
                "hard-link name. Choose the existing name, or a different name.")
        case let .destinationUnreadable(code):
            (.destinationUnreadable, "The existing file can’t be read (\(posixDescription(code))), so it " +
                "can’t be replaced safely. Choose a different name.")
        case .destinationAlreadyExists, .destinationIdentityChanged, .destinationMissing, .namespaceChanged:
            (.destinationChanged, "The destination changed while the document was being exported. Try again.")
        case .ownedDestination:
            (.ownedDestination, "That file is open in Plainsong or reserved by it (a document, a recovery " +
                "copy, or a quarantined file). Choose another name.")
        case .symbolicLinkDestination, .symbolicLinkInParentPath, .nonRegularDestination:
            (.linkOrNonRegularDestination, "The destination, or a folder on its path, is a link or not a " +
                "regular file. Choose a different name or location.")
        case .unsupportedVolumeSemantics, .stagingDirectoryOnDifferentDevice, .stagingDirectoryUnavailable,
             .stagingDirectoryInsideDestinationFolder:
            (.unsupportedLocation, "Plainsong can’t export safely to this location or volume. Choose a " +
                "folder on your Mac or in iCloud Drive.")
        case .volumeRootDestination:
            (.unsupportedLocation, "Plainsong can’t export to the top level of a drive. Choose a folder " +
                "on the drive instead.")
        case .stagingNotPermitted, .publicationNotPermitted, .parentAuthorityUnavailable:
            (.permissionMissing, "Plainsong wasn’t given permission to write there. Choose the location " +
                "again in the Export panel.")
        case .coordinationFailed:
            (.coordinationFailed, "iCloud Drive didn’t allow the file to be written right now. Try again " +
                "in a moment.")
        case .invalidDestinationURL, .unsupportedExtension:
            product == .pdf
                ? (.invalidName, "That name or location can’t be used for a PDF file. Choose a name ending " +
                    "in .pdf.")
                : (.invalidName, "That name or location can’t be used for an HTML file. Choose a name ending " +
                    "in .html.")
        case let .stagingUnavailable(code):
            (.writeFailed, "Writing failed (\(posixDescription(code))). Nothing was published.")
        case let .writeFailed(error):
            (.writeFailed, "Writing failed (\(writeErrorDescription(error))). Nothing was published.")
        }
    }

    static func indeterminate(
        _ write: ExportArtifactIndeterminateWrite,
        operationID: UInt64,
        product: ExportCommandProduct = .html
    ) -> ExportHTMLNotice {
        var lines = ["Plainsong couldn’t confirm the export to \(path(write.selectedURL))."]
        switch write.destinationState {
        case .holdsWriterBytes:
            lines.append(
                "That file now holds the \(product.artifactNoun), but cleanup couldn’t be confirmed."
            )
        case .provenUnchanged:
            lines.append("That file was not changed.")
        case .unknown:
            lines.append("Plainsong can’t tell what that file now contains; check it before relying on it.")
        }
        var revealURL: URL?
        switch write.residue {
        case .none:
            break
        case let .retained(url, .displacedOriginal):
            var line = "Your original file is now at \(path(url))."
            if write.residueIsInPurgeableTemporaryFolder {
                line += " This is a hidden temporary folder that macOS may clear, so recover the file now."
            }
            lines.append(line)
            revealURL = url
        case let .retained(url, .writerBytes):
            lines.append("A copy of the \(product.artifactNoun) remains at \(path(url)).")
            revealURL = url
        case let .retained(url, .unknown):
            lines.append("An unexpected item remains at \(path(url)). It may be your data; inspect it " +
                "before deleting anything.")
            revealURL = url
        case let .removalIndeterminate(url):
            lines.append("Plainsong couldn’t confirm whether \(path(url)) was removed. It may be your data; " +
                "inspect it before deleting anything.")
            revealURL = url
        }
        if let stagingURL = write.stagingURL, stagingURL != write.residue.url {
            lines.append("Temporary file to inspect: \(path(stagingURL)).")
        }
        if let directoryURL = write.itemReplacementDirectoryURL {
            lines.append("Temporary folder not proven removed: \(path(directoryURL)).")
            revealURL = revealURL ?? directoryURL
        }
        if !write.unprovenDirectoryURLs.isEmpty {
            let paths = write.unprovenDirectoryURLs.map(path).joined(separator: ", ")
            lines
                .append(
                    "Folders not proven removed: \(paths). They may already have existed and may be shared — do not delete them."
                )
        }
        return ExportHTMLNotice(
            operationID: operationID,
            group: .indeterminate,
            severity: .failure,
            title: "HTML Export Could Not Be Confirmed",
            message: lines.joined(separator: " "),
            revealURL: revealURL ?? write.selectedURL
        )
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
        case .changedIdentity, .changedContent, .namespaceChanged, .unstable:
            "the destination changed during the write"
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
