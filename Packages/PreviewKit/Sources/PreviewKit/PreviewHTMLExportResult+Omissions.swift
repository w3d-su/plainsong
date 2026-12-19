import Darwin
import Foundation

public extension PreviewHTMLExportResult {
    /// The opening tag the static serializer writes for each image that D3 replaced by an inert
    /// placeholder (`placeholderElement` in `preview-src/src/export-html-assets.ts`: class, then
    /// `role="img"`, then the alt-text label).
    ///
    /// Sanitized document content cannot produce this tag. Markdown drops raw HTML, and the MDX
    /// sanitizer drops `role` (`mdxSanitizeSchema`). In text and attribute values, `<` and `"`
    /// are escaped, so the literal tag never appears as data.
    internal static let omittedImagePlaceholderTag = #"<span class="export-image-placeholder" role="img""#
    private static let placeholderBytes = Array(omittedImagePlaceholderTag.utf8)

    /// How many images the D3 asset policy replaced by inert placeholders in a ready export.
    ///
    /// This counts both kinds of omission:
    /// - outcomes PreviewKit decided (containment, type, size, missing or unreadable, remote);
    /// - outcomes the serializer decided (aggregate limits, or an image WebKit could not decode).
    ///
    /// It is derived from the returned HTML alone and needs no bridge change. A failed export
    /// has no document, so it reports `0`.
    var omittedImageCount: Int {
        guard case let .ready(html, _, _) = self else { return 0 }
        if let count = html.utf8.withContiguousStorageIfAvailable({ bytes in
            Self.countOmissions(in: UnsafeRawBufferPointer(bytes))
        }) {
            return count
        }
        return Data(html.utf8).withUnsafeBytes(Self.countOmissions)
    }

    nonisolated func prepareFileExport(includeHTML: Bool) async -> (html: Data?, omittedImageCount: Int) {
        await prepareFileExport(includeHTML: includeHTML, willPrepare: {})
    }

    internal func prepareFileExport(
        includeHTML: Bool,
        willPrepare: @escaping @Sendable () -> Void
    ) async -> (html: Data?, omittedImageCount: Int) {
        await Task.detached(priority: .userInitiated) { () -> (Data?, Int) in
            willPrepare()
            guard includeHTML, case let .ready(html, _, _) = self else { return (nil, omittedImageCount) }
            let bytes = Data(html.utf8)
            return (bytes, bytes.withUnsafeBytes(Self.countOmissions))
        }.value
    }

    private static func countOmissions(in haystack: UnsafeRawBufferPointer) -> Int {
        guard let base = haystack.baseAddress, !placeholderBytes.isEmpty else { return 0 }
        return placeholderBytes.withUnsafeBytes { needle in
            var count = 0
            var offset = 0
            while haystack.count - offset >= needle.count,
                  let found = memmem(base + offset, haystack.count - offset, needle.baseAddress, needle.count)
            {
                count += 1
                offset = UnsafeRawPointer(found) - base + needle.count
            }
            return count
        }
    }
}
