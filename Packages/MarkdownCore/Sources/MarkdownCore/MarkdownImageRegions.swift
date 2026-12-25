import Foundation

/// Exact UTF-16 source ranges for one inline Markdown image. Source-model value only.
public struct MarkdownInlineImageRegion: Sendable, Equatable {
    public let sourceRange: NSRange
    public let altTextRange: NSRange
    public let sourcePathRange: NSRange
    /// Includes the surrounding double quotes, for example `"title"`.
    public let titleRange: NSRange?
    public let chromeRanges: MarkdownInlineImageChromeRanges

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
        in source: String,
        sourceRange: NSRange,
        altTextRange: NSRange,
        sourcePathRange: NSRange,
        titleRange: NSRange? = nil
    ) {
        let storage = source as NSString
        guard sourceRange.fits(inUTF16Length: storage.length),
              altTextRange.isWithin(sourceRange),
              sourcePathRange.isWithin(sourceRange),
              titleRange.map({ $0.isWithin(sourceRange) }) ?? true,
              sourceRange.length >= 5
        else { return nil }

        let opening = NSRange(location: sourceRange.location, length: 2)
        let separator = NSRange(location: NSMaxRange(altTextRange), length: 2)
        let closing = NSRange(location: NSMaxRange(sourceRange) - 1, length: 1)

        guard altTextRange.location == NSMaxRange(opening),
              sourcePathRange.location == NSMaxRange(separator),
              NSMaxRange(separator) <= NSMaxRange(sourceRange),
              storage.substring(with: opening) == "![",
              storage.substring(with: separator) == "](",
              storage.substring(with: closing) == ")",
              sourcePathRange.length > 0
        else { return nil }

        let path = storage.substring(with: sourcePathRange)
        guard !(path.hasPrefix("<") && path.hasSuffix(">")) else { return nil }

        let pathEnd = NSMaxRange(sourcePathRange)
        if let titleRange {
            let titleText = storage.substring(with: titleRange)
            guard titleRange.location >= pathEnd,
                  NSMaxRange(titleRange) <= closing.location,
                  Self.isWhitespace(storage, from: pathEnd, to: titleRange.location),
                  Self.isWhitespace(storage, from: NSMaxRange(titleRange), to: closing.location),
                  titleText.utf16.count >= 2, titleText.hasPrefix("\""), titleText.hasSuffix("\"")
            else { return nil }
        } else if !Self.isWhitespace(storage, from: pathEnd, to: closing.location) {
            return nil
        }

        self.sourceRange = sourceRange
        self.altTextRange = altTextRange
        self.sourcePathRange = sourcePathRange
        self.titleRange = titleRange
        chromeRanges = MarkdownInlineImageChromeRanges(opening: opening, separator: separator, closing: closing)
    }

    public func offset(by delta: Int) -> Self {
        Self(
            sourceRange: sourceRange.shifted(by: delta),
            altTextRange: altTextRange.shifted(by: delta),
            sourcePathRange: sourcePathRange.shifted(by: delta),
            titleRange: titleRange?.shifted(by: delta),
            chromeRanges: chromeRanges.shifted(by: delta)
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

    private static func isWhitespace(_ storage: NSString, from start: Int, to end: Int) -> Bool {
        guard end >= start, end <= storage.length else { return false }
        return start == end || storage.substring(with: NSRange(location: start, length: end - start))
            .allSatisfy(\.isWhitespace)
    }
}

public struct MarkdownInlineImageChromeRanges: Sendable, Equatable {
    public let opening: NSRange
    public let separator: NSRange
    public let closing: NSRange

    public init(opening: NSRange, separator: NSRange, closing: NSRange) {
        self.opening = opening
        self.separator = separator
        self.closing = closing
    }

    fileprivate func shifted(by delta: Int) -> Self {
        Self(
            opening: opening.shifted(by: delta),
            separator: separator.shifted(by: delta),
            closing: closing.shifted(by: delta)
        )
    }
}

public struct MarkdownImageWorkspaceSource: Sendable, Equatable {
    public let source: String
    public let resolvedWorkspaceRelativePath: String?
    public let fileByteCount: Int64?
    public let isInsideWorkspaceRoot: Bool
    public let hasDirectoryScope: Bool

    public init(
        source: String,
        resolvedWorkspaceRelativePath: String?,
        fileByteCount: Int64?,
        isInsideWorkspaceRoot: Bool,
        hasDirectoryScope: Bool
    ) {
        self.source = source
        self.resolvedWorkspaceRelativePath = resolvedWorkspaceRelativePath
        self.fileByteCount = fileByteCount
        self.isInsideWorkspaceRoot = isInsideWorkspaceRoot
        self.hasDirectoryScope = hasDirectoryScope
    }
}

public enum MarkdownImageThumbnailEligibility: Sendable, Equatable {
    case thumbnailEligible
    case stayRaw(MarkdownImageStayRawReason)
}

public enum MarkdownImageStayRawReason: Sendable, Equatable {
    case emptySource
    case remoteHTTPSource(scheme: String)
    case dataSource
    case fileSource
    case unsupportedSourceScheme(String)
    case noDirectoryScope
    case outsideWorkspace
    case unresolvedWorkspacePath
    case unsupportedPathExtension(String)
    case missingFileSize
    case fileTooLarge(actualBytes: Int64, maximumBytes: Int64)
}

public enum MarkdownImageAssetPolicy {
    public static let maximumFileSizeBytes: Int64 = 10 * 1024 * 1024

    public static let mimeTypesByPathExtension: [String: String] = [
        "gif": "image/gif",
        "jpeg": "image/jpeg",
        "jpg": "image/jpeg",
        "png": "image/png",
        "webp": "image/webp",
    ]

    public static let allowedPathExtensions = Set(mimeTypesByPathExtension.keys)

    public static func mimeType(forPathExtension pathExtension: String) -> String? {
        mimeTypesByPathExtension[pathExtension.lowercased()]
    }

    public static func isAllowedPathExtension(_ pathExtension: String) -> Bool {
        mimeType(forPathExtension: pathExtension) != nil
    }
}

public enum MarkdownImageThumbnailPolicy {
    public static func eligibility(for source: MarkdownImageWorkspaceSource) -> MarkdownImageThumbnailEligibility {
        let trimmed = source.source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .stayRaw(.emptySource) }
        if let schemeReason = schemeRejection(for: trimmed) { return .stayRaw(schemeReason) }
        if let workspaceReason = workspaceRejection(for: source) { return .stayRaw(workspaceReason) }
        return .thumbnailEligible
    }

    private static func schemeRejection(for trimmed: String) -> MarkdownImageStayRawReason? {
        guard let scheme = sourceScheme(in: trimmed) else { return nil }
        return switch scheme {
        case "http", "https": .remoteHTTPSource(scheme: scheme)
        case "data": .dataSource
        case "file": .fileSource
        default: .unsupportedSourceScheme(scheme)
        }
    }

    private static func workspaceRejection(for source: MarkdownImageWorkspaceSource) -> MarkdownImageStayRawReason? {
        guard source.hasDirectoryScope else { return .noDirectoryScope }
        guard source.isInsideWorkspaceRoot else { return .outsideWorkspace }
        guard let path = source.resolvedWorkspaceRelativePath else { return .unresolvedWorkspacePath }
        let ext = (path as NSString).pathExtension.lowercased()
        guard MarkdownImageAssetPolicy.isAllowedPathExtension(ext) else { return .unsupportedPathExtension(ext) }
        guard let bytes = source.fileByteCount else { return .missingFileSize }
        guard bytes <= MarkdownImageAssetPolicy.maximumFileSizeBytes else {
            return .fileTooLarge(actualBytes: bytes, maximumBytes: MarkdownImageAssetPolicy.maximumFileSizeBytes)
        }
        return nil
    }

    private static func sourceScheme(in source: String) -> String? {
        guard let colon = source.firstIndex(of: ":") else { return nil }
        let prefix = source[..<colon]
        guard let first = prefix.first, first.isASCII, first.isLetter,
              prefix.dropFirst().allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "+-.".contains($0)) })
        else { return nil }
        return prefix.lowercased()
    }
}

private extension NSRange {
    func isWithin(_ outer: NSRange) -> Bool {
        location != NSNotFound && length >= 0 && outer.length >= 0
            && location >= outer.location && NSMaxRange(self) <= NSMaxRange(outer)
    }

    func shifted(by delta: Int) -> NSRange {
        NSRange(location: location + delta, length: length)
    }
}
