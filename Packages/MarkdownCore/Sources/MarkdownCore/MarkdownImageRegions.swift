import Foundation

/// Exact UTF-16 source ranges for one inline Markdown image. Source-model value only.
public struct MarkdownInlineImageRegion: Sendable, Equatable {
    public let sourceRange: NSRange, altTextRange: NSRange, sourcePathRange: NSRange
    public let titleRange: NSRange?, chromeRanges: MarkdownInlineImageChromeRanges
    public var openingChromeRange: NSRange {
        chromeRanges.opening
    }

    public var separatorChromeRange: NSRange {
        chromeRanges.separator
    }

    public var closingChromeRange: NSRange {
        chromeRanges.closing
    }

    public init?(
        in source: String, sourceRange: NSRange, altTextRange: NSRange,
        sourcePathRange: NSRange, titleRange: NSRange? = nil
    ) {
        let ns = source as NSString
        func within(_ inner: NSRange) -> Bool {
            inner.location != NSNotFound && inner.length >= 0 && sourceRange.length >= 0
                && inner.location >= sourceRange.location && NSMaxRange(inner) <= NSMaxRange(sourceRange)
        }
        func isWS(_ start: Int, _ end: Int) -> Bool {
            end >= start && end <= ns.length
                && (start == end || ns.slice(start, end - start).allSatisfy(\.isWhitespace))
        }
        guard sourceRange.fits(inUTF16Length: ns.length), within(altTextRange), within(sourcePathRange),
              titleRange.map(within) ?? true, sourceRange.length >= 5 else { return nil }
        let opening = NSRange(sourceRange.location, 2), separator = NSRange(NSMaxRange(altTextRange), 2)
        let closing = NSRange(NSMaxRange(sourceRange) - 1, 1)
        guard altTextRange.location == NSMaxRange(opening), sourcePathRange.location == NSMaxRange(separator),
              NSMaxRange(separator) <= NSMaxRange(sourceRange), ns.substring(with: opening) == "![",
              ns.substring(with: separator) == "](", ns.substring(with: closing) == ")",
              sourcePathRange.length > 0 else { return nil }
        let path = ns.substring(with: sourcePathRange), pathEnd = NSMaxRange(sourcePathRange)
        guard !(path.hasPrefix("<") && path.hasSuffix(">")) else { return nil }
        if let titleRange {
            let title = ns.substring(with: titleRange)
            guard titleRange.location >= pathEnd, NSMaxRange(titleRange) <= closing.location,
                  isWS(pathEnd, titleRange.location), isWS(NSMaxRange(titleRange), closing.location),
                  title.utf16.count >= 2, title.hasPrefix("\""), title.hasSuffix("\"") else { return nil }
        } else if !isWS(pathEnd, closing.location) { return nil }
        self.sourceRange = sourceRange
        self.altTextRange = altTextRange
        self.sourcePathRange = sourcePathRange
        self.titleRange = titleRange
        chromeRanges = MarkdownInlineImageChromeRanges(opening: opening, separator: separator, closing: closing)
    }

    /// Translates a fragment-local region into document UTF-16 coordinates.
    public func offset(by delta: Int) -> Self {
        let shift: (NSRange) -> NSRange = { NSRange($0.location + delta, $0.length) }
        return Self(
            sourceRange: shift(sourceRange), altTextRange: shift(altTextRange),
            sourcePathRange: shift(sourcePathRange), titleRange: titleRange.map(shift),
            chromeRanges: .init(
                opening: shift(chromeRanges.opening),
                separator: shift(chromeRanges.separator),
                closing: shift(chromeRanges.closing)
            )
        )
    }

    private init(
        sourceRange: NSRange, altTextRange: NSRange, sourcePathRange: NSRange,
        titleRange: NSRange?, chromeRanges: MarkdownInlineImageChromeRanges
    ) {
        self.sourceRange = sourceRange
        self.altTextRange = altTextRange
        self.sourcePathRange = sourcePathRange
        self.titleRange = titleRange
        self.chromeRanges = chromeRanges
    }
}

public struct MarkdownInlineImageChromeRanges: Sendable, Equatable {
    public let opening: NSRange, separator: NSRange, closing: NSRange
    public init(opening: NSRange, separator: NSRange, closing: NSRange) {
        self.opening = opening
        self.separator = separator
        self.closing = closing
    }
}

/// Workspace-derived facts about an image source. WorkspaceKit owns resolving and
/// statting paths; MarkdownCore only evaluates this value and never performs file I/O.
public struct MarkdownImageWorkspaceSource: Sendable, Equatable {
    public let source: String, resolvedWorkspaceRelativePath: String?, fileByteCount: Int64?
    public let isInsideWorkspaceRoot: Bool, hasDirectoryScope: Bool

    public init(
        source: String, resolvedWorkspaceRelativePath: String?, fileByteCount: Int64?,
        isInsideWorkspaceRoot: Bool, hasDirectoryScope: Bool
    ) {
        self.source = source
        self.resolvedWorkspaceRelativePath = resolvedWorkspaceRelativePath
        self.fileByteCount = fileByteCount
        self.isInsideWorkspaceRoot = isInsideWorkspaceRoot
        self.hasDirectoryScope = hasDirectoryScope
    }
}

public enum MarkdownImageThumbnailEligibility: Sendable,
    Equatable { case thumbnailEligible, stayRaw(MarkdownImageStayRawReason) }

public enum MarkdownImageStayRawReason: Sendable, Equatable {
    case emptySource, remoteHTTPSource(scheme: String), dataSource, fileSource, unsupportedSourceScheme(String)
    case noDirectoryScope, outsideWorkspace, unresolvedWorkspacePath, unsupportedPathExtension(String)
    case missingFileSize, fileTooLarge(actualBytes: Int64, maximumBytes: Int64)
}

/// Shared native raster policy. PreviewKit and WorkspaceKit consume these constants so
/// thumbnail eligibility cannot drift from the existing preview security policy.
public enum MarkdownImageAssetPolicy {
    public static let maximumFileSizeBytes: Int64 = 10 * 1024 * 1024
    public static let mimeTypesByPathExtension = [
        "gif": "image/gif", "jpeg": "image/jpeg", "jpg": "image/jpeg", "png": "image/png", "webp": "image/webp",
    ]
    public static let allowedPathExtensions = Set(mimeTypesByPathExtension.keys)
    public static func mimeType(forPathExtension pathExtension: String)
        -> String?
    {
        mimeTypesByPathExtension[pathExtension.lowercased()]
    }

    public static func isAllowedPathExtension(_ pathExtension: String)
        -> Bool
    {
        mimeType(forPathExtension: pathExtension) != nil
    }
}

public enum MarkdownImageThumbnailPolicy {
    public static func eligibility(for source: MarkdownImageWorkspaceSource) -> MarkdownImageThumbnailEligibility {
        let trimmed = source.source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .stayRaw(.emptySource) }
        if let reason = schemeReason(trimmed) { return .stayRaw(reason) }
        guard source.hasDirectoryScope else { return .stayRaw(.noDirectoryScope) }
        guard source.isInsideWorkspaceRoot else { return .stayRaw(.outsideWorkspace) }
        guard let path = source.resolvedWorkspaceRelativePath else { return .stayRaw(.unresolvedWorkspacePath) }
        let ext = (path as NSString).pathExtension.lowercased()
        guard MarkdownImageAssetPolicy.isAllowedPathExtension(ext)
        else { return .stayRaw(.unsupportedPathExtension(ext)) }
        guard let bytes = source.fileByteCount else { return .stayRaw(.missingFileSize) }
        return bytes <= MarkdownImageAssetPolicy.maximumFileSizeBytes
            ? .thumbnailEligible : .stayRaw(.fileTooLarge(
                actualBytes: bytes,
                maximumBytes: MarkdownImageAssetPolicy.maximumFileSizeBytes
            ))
    }

    private static func schemeReason(_ trimmed: String) -> MarkdownImageStayRawReason? {
        guard let colon = trimmed.firstIndex(of: ":") else { return nil }
        let pre = trimmed[..<colon]
        guard let first = pre.first, first.isASCII, first.isLetter,
              pre.dropFirst().allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "+-.".contains($0)) })
        else { return nil }
        let scheme = pre.lowercased()
        return switch scheme {
        case "http", "https": .remoteHTTPSource(scheme: scheme)
        case "data": .dataSource
        case "file": .fileSource
        default: .unsupportedSourceScheme(scheme)
        }
    }
}
