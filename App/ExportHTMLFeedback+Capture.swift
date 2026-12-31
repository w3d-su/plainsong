import Foundation
import PreviewKit

/// PDF/Print wording for `ExportHTMLNoticeMapper`, kept in an extension to keep the main
/// feedback file inside the lint length budget.
extension ExportHTMLNoticeMapper {
    static func failureTitle(for product: ExportCommandProduct) -> String {
        switch product {
        case .html: failureTitle
        case .pdf: "Could Not Export as PDF"
        case .print: "Could Not Print"
        }
    }

    static func renderFailureDetail(_ reason: String,
                                    product: ExportCommandProduct) -> (ExportHTMLNoticeGroup, String)
    {
        switch reason {
        case "mdx-stale-or-error":
            (.mdxError,
             "The MDX document has a syntax error, so it can’t be exported. Fix the error shown in " +
                 "the preview, then export again.")
        case "html-too-large":
            (.resourceFailed, tooLargeDetail(for: product))
        case "pdf-too-large" where product == .pdf:
            (.resourceFailed, "The exported PDF exceeds the 128 MiB limit. Reduce image sizes or split the document.")
        case "request-too-large":
            (.resourceFailed, "The source document is too large to send to the renderer. Split it into smaller files.")
        case "invalid-export-resources", "invalid-finalization", "resources-changed", "image-undecoded":
            (.resourceFailed, "The document’s images or fonts couldn’t be prepared for export. Try again.")
        case "timeout", "renderer-exit-timeout":
            (.renderFailed, "The export took too long. Try again.")
        case "renderer-deadline":
            (
                .renderFailed,
                "The export exceeded the 3-minute limit. Split the document or reduce the size of its images."
            )
        case _ where reason.hasPrefix("renderer-exited("):
            (.renderFailed, "The export renderer stopped unexpectedly. Try exporting again.")
        default:
            (.renderFailed, "The document couldn’t be rendered for export. Try again.")
        }
    }

    /// Every `ExportPDFCaptureError` case gets an actionable, product-aware line; the
    /// oversize-atomic and positioned-content causes are named directly rather than
    /// hidden behind the generic render failure.
    static func captureDetail(_ error: ExportPDFCaptureError, product: ExportCommandProduct) -> String {
        switch error {
        case .oversizeAtomicBox:
            product == .print
                ? "A diagram, image, or formula is too tall to print (over 200 inches). " +
                "Shrink or split it, then try again."
                : "A diagram, image, or formula is taller than a PDF page can hold (200 inches). " +
                "Shrink or split it, then try again."
        case .breakCrossesPositionedContent:
            product == .print
                ? "An element with floating, sticky, or transformed styling sits where a page " +
                "break is needed, so the document can’t be split into printed pages safely. " +
                "Remove that styling, then try again."
                : "An element with floating, sticky, or transformed styling sits where a page " +
                "break is needed, so the PDF can’t be split into pages safely. " +
                "Remove that styling, then try again."
        case let .oversizeCaptureArea(widthPoints, heightPoints):
            Self.oversizeCaptureAreaDetail(
                product: product, widthPoints: widthPoints, heightPoints: heightPoints
            )
        case .webContentProcessTerminated, .invalidated:
            product == .print
                ? "The renderer stopped while preparing the document for printing. Try again."
                : "The renderer stopped while preparing the PDF. Try again."
        case .geometryUnstable:
            product == .print
                ? "The layout kept changing while preparing the document for printing. Try again."
                : "The layout kept changing while preparing the PDF. Try again."
        case .pageCountMismatch:
            product == .print
                ? "Print failed because of an internal pagination error. Please report this issue."
                : "Export failed because of an internal pagination error. Please report this issue."
        case .captureFailed, .emptyDocument:
            "The document couldn’t be rendered for export. Try again."
        }
    }

    /// The capture-area refusal message with the box's size named in inches.
    private static func oversizeCaptureAreaDetail(
        product: ExportCommandProduct, widthPoints: CGFloat, heightPoints: CGFloat
    ) -> String {
        let size = "\(inchesDetail(widthPoints)) × \(inchesDetail(heightPoints))"
        return product == .print
            ? "An element is too large to print (about \(size) inches). " +
            "Split the table or make the image smaller, then print again."
            : "An element is too large to export as one PDF page (about \(size) inches). " +
            "Split the table or make the image smaller, then export again."
    }

    /// Points rendered as inches for the capture-area message: locale-aware, whole
    /// numbers once the value reaches ten inches, one decimal below.
    static func inchesDetail(_ points: CGFloat) -> String {
        let value = Double(points) / 72
        return value.formatted(.number.precision(.fractionLength(value >= 10 ? 0 : 1)))
    }

    /// The 64 MiB serialization limit named for the actual product.
    static func tooLargeDetail(for product: ExportCommandProduct) -> String {
        switch product {
        case .html:
            "The exported HTML exceeds the 64 MiB limit. Reduce the document’s images or content, then try again."
        case .pdf:
            "This document is too large to export as PDF (64 MiB limit). Reduce the document’s images or content, then try again."
        case .print:
            "This document is too large to print (64 MiB limit). Reduce the document’s images or content, then try again."
        }
    }
}
