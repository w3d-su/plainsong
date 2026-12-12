import Foundation

/// One edit App asks the editor to make for another view, such as a preview checkbox
/// click. It names the document and revision App read `range` from: an editor that holds
/// another document (a deferred switch) or another revision refuses it, so the edit can
/// never land in a document the user did not click.
public struct EditorTextReplacement: Equatable {
    /// The App binding the editor must have installed.
    public let bindingID: EditorDocumentBindingID
    /// The source revision `range` was read from. The installed source must still be at it.
    public let revision: Int
    /// UTF-16 range in that source.
    public let range: NSRange
    /// The exact UTF-16 text `range` must still hold.
    public let expected: String
    public let replacement: String

    public init(
        bindingID: EditorDocumentBindingID,
        revision: Int,
        range: NSRange,
        expected: String,
        replacement: String
    ) {
        self.bindingID = bindingID
        self.revision = revision
        self.range = range
        self.expected = expected
        self.replacement = replacement
    }
}
