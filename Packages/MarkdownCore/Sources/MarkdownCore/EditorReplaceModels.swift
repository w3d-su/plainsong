import Foundation

public enum EditorReplaceLimits {
    public static let maximumReplacementUTF16Length = 256
    public static let maximumGrowthUTF16 = EditorFindLimits.retainedMatchCeiling * maximumReplacementUTF16Length
    public static let cancellationMatchChunk = 64
    public static let cancellationUTF16Chunk = 65536
    public static let maximumProgressUpdates = 100
}

public enum EditorReplaceValueValidity: Equatable, Sendable {
    case valid
    case exceedsMaximumUTF16Length
    case containsNewline
}

public enum EditorReplacePlanRefusal: Equatable, Sendable, Error {
    case invalidReplacement(EditorReplaceValueValidity)
    case emptySession
    case noCurrentMatch
    case truncatedSession
    case projectedLengthOverflow
}

public struct EditorReplaceOneMatchPlan: Equatable, Sendable {
    public let query: TextSearchQuery
    public let match: TextSearchMatch
    public let replacement: String
    public let isLiteralIdentical: Bool
    public let resumeUTF16: Int
}

public struct EditorReplaceBatchPlan: Equatable, Sendable {
    public let query: TextSearchQuery
    public let replacement: String
    public let allRanges: [NSRange]
    public let differingRanges: [NSRange]
    public let changedCount: Int
    public let totalCount: Int
    public let enclosingRange: NSRange?
    public let projectedUTF16Length: Int

    public var isNoOp: Bool {
        changedCount == 0
    }
}

public struct EditorReplaceContinuation: Equatable, Sendable {
    public let session: EditorFindSession
    public let resumeUTF16: Int
    public let collapsedSelection: NSRange
}

public enum EditorReplaceBatchPreparationFailure: Equatable, Sendable, Error {
    case cancelled
    case invalidPlan(EditorReplacePlanRefusal)
}

public struct EditorReplacePreparationChunk: Equatable, Sendable {
    public let plannedMatchCount: Int
    public let copiedUTF16Count: Int
}

public struct EditorReplacePreparationProgress: Equatable, Sendable {
    public let completedMatchCount: Int
    public let totalMatchCount: Int
}

public struct EditorReplacePreparedBatch: Equatable, Sendable {
    public let plan: EditorReplaceBatchPlan
    public let replacementSlice: String?
    public let sourceSnapshot: String
    public let expectedSource: String
    public let postSelection: NSRange
}
