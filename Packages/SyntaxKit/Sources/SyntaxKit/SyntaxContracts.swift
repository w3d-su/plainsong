import Foundation
import MarkdownCore

public struct SyntaxRequest: Sendable {
    public let requestID: UUID
    public let version: Int
    public let source: String
    public let fileKind: FileKind
    public let visibleRange: NSRange

    public init(requestID: UUID, version: Int, source: String, fileKind: FileKind, visibleRange: NSRange) {
        self.requestID = requestID
        self.version = version
        self.source = source
        self.fileKind = fileKind
        self.visibleRange = visibleRange
    }
}

public struct SyntaxResult: Sendable {
    public let requestID: UUID
    public let version: Int
    public let coveredRange: NSRange
    public let tokens: [MarkdownSyntaxToken]

    public init(requestID: UUID, version: Int, coveredRange: NSRange, tokens: [MarkdownSyntaxToken]) {
        self.requestID = requestID
        self.version = version
        self.coveredRange = coveredRange
        self.tokens = tokens
    }
}

public enum SyntaxFailure: Error, Equatable, Sendable {
    case unavailable
    case invalidRange
    case parserFailed
}

public protocol MarkdownSyntaxTokenizing: Sendable {
    func tokens(for request: SyntaxRequest) async throws -> SyntaxResult
}

/// Semantic kinds shared by syntax providers across platforms.
/// Ranges are absolute UTF-16 offsets in the complete source, never UTF-8 bytes.
public struct MarkdownSyntaxToken: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case frontmatter
        case frontmatterKey
        case headingMarker
        case headingText(level: Int)
        case listMarker
        case codeBlock
        case codeFenceMarker
        case codeFenceInfo
        case inlineCode
        case strong
        case emphasis
        case linkText
        case linkDestination
        case quoteMarker
        case tableHeader
        case tableDelimiter
        case tablePipe
        case mdxSource
        case tsxKeyword
        case tsxString
        case tsxTag
        case tsxAttribute
        case tsxPunctuation
    }

    public let kind: Kind
    public let range: NSRange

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
        do { parser = try MarkdownSyntaxParser() } catch { throw SyntaxFailure.parserFailed }
        isCancelled = { Task.isCancelled }
    }

    /// Test seam. Production cancellation still goes through `Task.isCancelled`.
    init(cancellingBeforeReturn: Bool) throws {
        do { parser = try MarkdownSyntaxParser() } catch { throw SyntaxFailure.parserFailed }
        if cancellingBeforeReturn {
            isCancelled = { true }
        } else {
            isCancelled = { Task.isCancelled }
        }
    }

    public func tokens(for request: SyntaxRequest) async throws -> SyntaxResult {
        if isCancelled() { throw CancellationError() }
        let sourceLength = (request.source as NSString).length
        guard request.visibleRange.location != NSNotFound, request.visibleRange.location >= 0,
              request.visibleRange.length >= 0 else { throw SyntaxFailure.invalidRange }

        let coveredRange = MarkdownSyntaxParser.visibleHighlightRange(
            in: request.source, requestedRange: request.visibleRange
        )
        let parsedTokens = parser.tokens(
            in: request.source, fileKind: request.fileKind, expandedVisibleRange: coveredRange
        )
        if isCancelled() { throw CancellationError() }
        guard coveredRange.location >= 0, NSMaxRange(coveredRange) <= sourceLength else {
            throw SyntaxFailure.invalidRange
        }
        return SyntaxResult(
            requestID: request.requestID, version: request.version,
            coveredRange: coveredRange, tokens: parsedTokens
        )
    }
}
