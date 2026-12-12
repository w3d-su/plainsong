import Foundation
import MarkdownCore

public enum PreviewBridge {
    public static let protocolVersion = 12
}

public enum BridgeMessageName: String, CaseIterable, Codable, Sendable {
    case ready
    case render
    case renderComplete
    case scrollToLine
    case previewScrolled
    case linkClicked
    case checkboxToggled
    case textEdited
    case setTheme
    case exportHTML
    case exportHTMLResult
}

public enum PreviewFileKind: String, Codable, Sendable {
    case md
    case mdx

    public init(_ fileKind: FileKind) {
        switch fileKind {
        case .markdown:
            self = .md
        case .mdx:
            self = .mdx
        }
    }
}

/// How a single line ending inside a paragraph shows in the preview and its exports
/// (`project-reference.md` §7.2, §11). The Markdown source is never changed.
public enum PreviewLineBreaks: String, CaseIterable, Codable, Sendable {
    /// CommonMark: a soft line break, shown as a space.
    case standard
    /// Shown as a line break, as a hard break would be.
    case preserve
}

public struct ReadyPayload: Codable, Equatable, Sendable {
    public let protocolVersion: Int

    public init(protocolVersion: Int) {
        self.protocolVersion = protocolVersion
    }
}

public struct RenderPayload: Codable, Equatable, Sendable {
    /// Controller-assigned, globally monotonic render-request id. Used as the
    /// stale-drop key so renders are ordered across document switches. `version`
    /// (below) resets to 0 per `DocumentSession`, so it must NOT drive dropping.
    public let renderID: Int
    /// Document version of the rendered text, used only for checkbox writeback
    /// round-tripping (`checkboxToggled` must match `DocumentSession.version`).
    public let version: Int
    public let fileKind: PreviewFileKind
    public let text: String
    public let baseDir: String?
    public let assetRootID: String
    public let theme: String
    public let allowRemoteImages: Bool
    /// v9.
    public let lineBreaks: PreviewLineBreaks
    /// v10: the text edit made in the preview whose result `text` is, when it is one. A
    /// render without it carries a change the preview's edits did not make.
    public let textEdit: TextEditReference?
    /// v11: whether text in the preview may be edited (`setTheme` carries it too).
    public let textEditing: Bool

    public init(
        renderID: Int,
        version: Int,
        fileKind: PreviewFileKind,
        text: String,
        baseDir: String?,
        theme: String,
        allowRemoteImages: Bool,
        assetRootID: String = "",
        lineBreaks: PreviewLineBreaks = .standard,
        textEdit: TextEditReference? = nil,
        textEditing: Bool = false
    ) {
        self.renderID = renderID
        self.version = version
        self.fileKind = fileKind
        self.text = text
        self.baseDir = baseDir
        self.assetRootID = assetRootID
        self.theme = theme
        self.allowRemoteImages = allowRemoteImages
        self.lineBreaks = lineBreaks
        self.textEdit = textEdit
        self.textEditing = textEditing
    }

    public init(
        change: DocumentTextChange,
        renderID: Int,
        theme: String,
        allowRemoteImages: Bool,
        baseDir: String? = nil,
        assetRootID: String = "",
        lineBreaks: PreviewLineBreaks = .standard,
        textEdit: TextEditReference? = nil,
        textEditing: Bool = false
    ) {
        self.init(
            renderID: renderID,
            version: change.version,
            fileKind: PreviewFileKind(change.fileKind),
            text: change.text,
            baseDir: baseDir,
            theme: theme,
            allowRemoteImages: allowRemoteImages,
            assetRootID: assetRootID,
            lineBreaks: lineBreaks,
            textEdit: textEdit,
            textEditing: textEditing
        )
    }
}

/// An edit of a chain of text edits made in the preview: the render the chain started
/// from, and the edit's 1-based place in it. `sequence` 0 is the chain's starting text.
public struct TextEditReference: Codable, Equatable, Sendable {
    public let renderID: Int
    public let sequence: Int

    public init(renderID: Int, sequence: Int) {
        self.renderID = renderID
        self.sequence = sequence
    }
}

public struct RenderCompletePayload: Codable, Equatable, Sendable {
    public let renderID: Int
    public let version: Int
    public let blockCount: Int

    public init(renderID: Int, version: Int, blockCount: Int) {
        self.renderID = renderID
        self.version = version
        self.blockCount = blockCount
    }
}

public struct ScrollToLinePayload: Codable, Equatable, Sendable {
    public let line: Int
    public let animated: Bool

    public init(line: Int, animated: Bool) {
        self.line = line
        self.animated = animated
    }
}

public struct PreviewScrolledPayload: Codable, Equatable, Sendable {
    public let topVisibleLine: Int

    public init(topVisibleLine: Int) {
        self.topVisibleLine = topVisibleLine
    }
}

public struct LinkClickedPayload: Codable, Equatable, Sendable {
    public let href: String

    public init(href: String) {
        self.href = href
    }
}

public struct CheckboxToggledPayload: Codable, Equatable, Sendable {
    public let renderID: Int
    public let line: Int
    public let checked: Bool
    public let version: Int

    public init(renderID: Int, line: Int, checked: Bool, version: Int) {
        self.renderID = renderID
        self.line = line
        self.checked = checked
        self.version = version
    }
}

/// v12: how a text edit made in the preview groups with the editor's undo steps
/// (`docs/preview-text-editing-design.md` §2.8). An edit without one is typing: an insertion
/// continues the run of insertions it ends, or starts one.
public enum TextEditUndoStep: String, Codable, Equatable, Sendable {
    /// A step of its own, which nothing joins: Return, Shift-Return, and a Backspace that
    /// joins or removes blocks.
    case own
    /// The first edit of a new step, which the typing after it joins: the first text of a
    /// block that is in the page only.
    case first
}

/// v10: one edit of the source, planned in the preview. `renderID` and `version` name the
/// render the chain of edits started from. `offset` and `length` are a UTF-16 range of
/// the source after the chain's earlier edits, and `expected` is the text that range holds.
public struct TextEditedPayload: Codable, Equatable, Sendable {
    public let renderID: Int
    public let version: Int
    public let sequence: Int
    public let offset: Int
    public let length: Int
    public let replacement: String
    public let expected: String
    /// v12: nil for typing.
    public let undoStep: TextEditUndoStep?

    public init(
        renderID: Int,
        version: Int,
        sequence: Int,
        offset: Int,
        length: Int,
        replacement: String,
        expected: String,
        undoStep: TextEditUndoStep? = nil
    ) {
        self.renderID = renderID
        self.version = version
        self.sequence = sequence
        self.offset = offset
        self.length = length
        self.replacement = replacement
        self.expected = expected
        self.undoStep = undoStep
    }
}

public struct SetThemePayload: Codable, Equatable, Sendable {
    public let theme: String
    public let allowRemoteImages: Bool
    /// v11: whether text in the preview may be edited.
    public let textEditing: Bool

    public init(theme: String, allowRemoteImages: Bool, textEditing: Bool = false) {
        self.theme = theme
        self.allowRemoteImages = allowRemoteImages
        self.textEditing = textEditing
    }
}

public enum BridgeMessage: Equatable, Sendable {
    case ready(ReadyPayload)
    case render(RenderPayload)
    case renderComplete(RenderCompletePayload)
    case scrollToLine(ScrollToLinePayload)
    case previewScrolled(PreviewScrolledPayload)
    case linkClicked(LinkClickedPayload)
    case checkboxToggled(CheckboxToggledPayload)
    case textEdited(TextEditedPayload)
    case setTheme(SetThemePayload)
    /// v6 discovery/finalization includes an optional parsed frontmatter documentTitle.
    case exportHTML(ExportHTMLPayload)
    case exportHTMLResult(ExportHTMLResultPayload)

    public var name: BridgeMessageName {
        switch self {
        case .ready:
            .ready
        case .render:
            .render
        case .renderComplete:
            .renderComplete
        case .scrollToLine:
            .scrollToLine
        case .previewScrolled:
            .previewScrolled
        case .linkClicked:
            .linkClicked
        case .checkboxToggled:
            .checkboxToggled
        case .textEdited:
            .textEdited
        case .setTheme:
            .setTheme
        case .exportHTML:
            .exportHTML
        case .exportHTMLResult:
            .exportHTMLResult
        }
    }
}

extension BridgeMessage: Codable {
    private enum CodingKeys: String, CodingKey {
        case name
        case payload
    }

    // swiftlint:disable:next cyclomatic_complexity
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let name = try container.decode(BridgeMessageName.self, forKey: .name)

        switch name {
        case .ready:
            self = try .ready(container.decode(ReadyPayload.self, forKey: .payload))
        case .render:
            self = try .render(container.decode(RenderPayload.self, forKey: .payload))
        case .renderComplete:
            self = try .renderComplete(container.decode(RenderCompletePayload.self, forKey: .payload))
        case .scrollToLine:
            self = try .scrollToLine(container.decode(ScrollToLinePayload.self, forKey: .payload))
        case .previewScrolled:
            self = try .previewScrolled(container.decode(PreviewScrolledPayload.self, forKey: .payload))
        case .linkClicked:
            self = try .linkClicked(container.decode(LinkClickedPayload.self, forKey: .payload))
        case .checkboxToggled:
            self = try .checkboxToggled(container.decode(CheckboxToggledPayload.self, forKey: .payload))
        case .textEdited:
            self = try .textEdited(container.decode(TextEditedPayload.self, forKey: .payload))
        case .setTheme:
            self = try .setTheme(container.decode(SetThemePayload.self, forKey: .payload))
        case .exportHTML:
            self = try .exportHTML(container.decode(ExportHTMLPayload.self, forKey: .payload))
        case .exportHTMLResult:
            self = try .exportHTMLResult(container.decode(ExportHTMLResultPayload.self, forKey: .payload))
        }
    }

    // swiftlint:disable:next cyclomatic_complexity
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)

        switch self {
        case let .ready(payload):
            try container.encode(payload, forKey: .payload)
        case let .render(payload):
            try container.encode(payload, forKey: .payload)
        case let .renderComplete(payload):
            try container.encode(payload, forKey: .payload)
        case let .scrollToLine(payload):
            try container.encode(payload, forKey: .payload)
        case let .previewScrolled(payload):
            try container.encode(payload, forKey: .payload)
        case let .linkClicked(payload):
            try container.encode(payload, forKey: .payload)
        case let .checkboxToggled(payload):
            try container.encode(payload, forKey: .payload)
        case let .textEdited(payload):
            try container.encode(payload, forKey: .payload)
        case let .setTheme(payload):
            try container.encode(payload, forKey: .payload)
        case let .exportHTML(payload):
            try container.encode(payload, forKey: .payload)
        case let .exportHTMLResult(payload):
            try container.encode(payload, forKey: .payload)
        }
    }
}
