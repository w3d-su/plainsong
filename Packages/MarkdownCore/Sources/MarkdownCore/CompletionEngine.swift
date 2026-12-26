import Foundation

public struct CompletionWorkspace: Equatable, Sendable {
    public var currentFilePath: String?
    public var markdownFilePaths: [String]
    public var imageFilePaths: [String]
    public var currentFileHeadingAnchors: [String]
    public var frontmatterKeys: [String]
    public var componentNames: [String]
    public var recentlyUsedCompletionIDs: [String]

    public init(
        currentFilePath: String? = nil,
        markdownFilePaths: [String] = [],
        imageFilePaths: [String] = [],
        currentFileHeadingAnchors: [String] = [],
        frontmatterKeys: [String] = [],
        componentNames: [String] = [],
        recentlyUsedCompletionIDs: [String] = []
    ) {
        self.currentFilePath = currentFilePath
        self.markdownFilePaths = markdownFilePaths
        self.imageFilePaths = imageFilePaths
        self.currentFileHeadingAnchors = currentFileHeadingAnchors
        self.frontmatterKeys = frontmatterKeys
        self.componentNames = componentNames
        self.recentlyUsedCompletionIDs = recentlyUsedCompletionIDs
    }

    public static let empty = CompletionWorkspace()

    var currentFileKind: FileKind {
        currentFilePath
            .flatMap { FileKind(fileExtension: ($0 as NSString).pathExtension) } ?? .markdown
    }
}

public struct Completion: Equatable, Identifiable, Sendable {
    public enum Kind: String, Equatable, Sendable {
        case snippet
        case language
        case filePath
        case imagePath
        case headingAnchor
        case emoji
        case frontmatterKey
        case component
    }

    public let id: String
    public let label: String
    public let insertText: String
    public let detail: String?
    public let kind: Kind
    public let replacementRange: NSRange

    public init(
        id: String? = nil,
        label: String,
        insertText: String,
        detail: String? = nil,
        kind: Kind,
        replacementRange: NSRange
    ) {
        self.id = id ?? "\(kind.rawValue):\(insertText)"
        self.label = label
        self.insertText = insertText
        self.detail = detail
        self.kind = kind
        self.replacementRange = replacementRange
    }
}

public struct CompletionEngine: Sendable {
    private static let lineEndings = CharacterSet(charactersIn: "\r\n")

    public init() {}

    /// Tests the current line up to the caret, before inserting `typed`.
    /// The caller must omit one leading U+FEFF only at document offset zero.
    /// This line-only check treats any remaining U+FEFF as content.
    public static func typingExtendsFenceInfo(linePrefix: @autoclosure () -> String?, typed: String) -> Bool {
        guard typed.utf16.count == 1, typed != "`", typed != "~", !typed.contains(where: \.isWhitespace),
              let prefix = linePrefix() else { return false }
        return CompletionContext.fenceInfo(in: CompletionContext.content(of: prefix)) != nil
    }

    public func complete(
        text: String,
        cursor: Int,
        workspace: CompletionWorkspace
    ) -> [Completion] {
        guard !Task.isCancelled else { return [] }
        let storage = text as NSString
        let cursor = min(max(cursor, 0), storage.length)
        let terminator = storage.rangeOfCharacter(from: Self.lineEndings, options: .backwards,
                                                  range: NSRange(location: 0, length: cursor))
        let start = terminator.location == NSNotFound ? 0 : NSMaxRange(terminator)
        if start == cursor, cursor > 0, cursor < storage.length,
           storage.character(at: cursor - 1) == 13, storage.character(at: cursor) == 10 { return [] }
        let prefix = storage.substring(with: NSRange(location: start, length: cursor - start))
        guard let context = CompletionContext.find(in: text, prefix: prefix, cursor: cursor, workspace: workspace)
        else { return [] }
        return completions(for: context, in: text, workspace: workspace)
    }
}
