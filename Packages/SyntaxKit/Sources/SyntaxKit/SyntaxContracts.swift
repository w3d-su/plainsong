import Foundation
import MarkdownCore

public struct SyntaxRequest: Sendable {
    public let requestID: UUID, version: Int, source: String, fileKind: FileKind, visibleRange: NSRange

    public init(requestID: UUID, version: Int, source: String, fileKind: FileKind, visibleRange: NSRange) {
        self.requestID = requestID
        self.version = version
        self.source = source
        self.fileKind = fileKind
        self.visibleRange = visibleRange
    }
}

public struct SyntaxResult: Sendable {
    public let requestID: UUID, version: Int, coveredRange: NSRange, tokens: [MarkdownSyntaxToken]

    public init(requestID: UUID, version: Int, coveredRange: NSRange, tokens: [MarkdownSyntaxToken]) {
        self.requestID = requestID
        self.version = version
        self.coveredRange = coveredRange
        self.tokens = tokens
    }
}

public enum SyntaxFailure: Error, Equatable, Sendable { case unavailable, invalidRange, parserFailed }

/// The provider serializes parser state off main and throws SyntaxFailure or
/// CancellationError. Cancellation cannot authorize an already-produced result.
public protocol MarkdownSyntaxTokenizing: Sendable {
    func tokens(for request: SyntaxRequest) async throws -> SyntaxResult
}

/// Semantic kinds shared by syntax providers across platforms.
/// Ranges are absolute UTF-16 offsets in the complete source, never UTF-8 bytes.
public struct MarkdownSyntaxToken: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case frontmatter, frontmatterKey, headingMarker, headingText(level: Int), listMarker, quoteMarker
        case codeBlock, codeFenceMarker, codeFenceInfo, inlineCode, strong, emphasis, linkText, linkDestination
        case tableHeader, tableDelimiter, tablePipe
        case mdxSource, tsxKeyword, tsxString, tsxTag, tsxAttribute, tsxPunctuation
    }

    public let kind: Kind, range: NSRange
    public init(kind: Kind, range: NSRange) {
        self.kind = kind
        self.range = range
    }
}

/// Serial syntax provider for Mac and iOS source mode.
public actor MarkdownSyntaxTokenizer: MarkdownSyntaxTokenizing {
    private let parser: MarkdownSyntaxParser
    private let isCancelled: @Sendable () -> Bool

    public init() throws {
        try self.init(cancellingBeforeReturn: false)
    }

    /// Test seam. Production cancellation still goes through `Task.isCancelled`.
    init(cancellingBeforeReturn: Bool) throws {
        do { parser = try MarkdownSyntaxParser() } catch { throw SyntaxFailure.parserFailed }
        isCancelled = { cancellingBeforeReturn || Task.isCancelled }
    }

    public func tokens(for request: SyntaxRequest) async throws -> SyntaxResult {
        if isCancelled() { throw CancellationError() }
        let sourceLength = (request.source as NSString).length
        guard request.visibleRange.location != NSNotFound,
              request.visibleRange.location >= 0, request.visibleRange.length >= 0
        else { throw SyntaxFailure.invalidRange }
        let covered = MarkdownSyntaxParser.visibleHighlightRange(
            in: request.source, requestedRange: request.visibleRange
        )
        let parsed = parser.tokens(in: request.source, fileKind: request.fileKind, expandedVisibleRange: covered)
        if isCancelled() { throw CancellationError() }
        guard covered.location >= 0, NSMaxRange(covered) <= sourceLength else { throw SyntaxFailure.invalidRange }
        return SyntaxResult(
            requestID: request.requestID,
            version: request.version,
            coveredRange: covered,
            tokens: parsed
        )
    }
}
