import Foundation

/// The selection of each document that one editor view has shown, by binding ID.
///
/// Every key writes a selection. The document written last is kept apart, so that a key costs the
/// same however many documents the view has shown, and the others need no limit.
struct EditorDocumentSelections: Equatable {
    private var latestID: EditorDocumentBindingID?
    private var latest: NSRange?
    private var earlier: [EditorDocumentBindingID?: NSRange] = [:]

    /// A document without a selection starts at 0: with `nil`, the editor would keep the range of the
    /// document before it. A view without a binding ID has one selection, `nil` until it is set.
    subscript(id: EditorDocumentBindingID?) -> NSRange? {
        get {
            let selection = id == latestID ? latest : earlier[id]
            return selection ?? (id == nil ? nil : NSRange(location: 0, length: 0))
        }
        set {
            if id != latestID {
                earlier[latestID] = latest
                latestID = id
            }
            latest = newValue
        }
    }
}
