import Foundation

/// The chain of text edits the preview has made to one document
/// (`docs/preview-text-editing-design.md` §2.7).
///
/// An edit is planned in JavaScript on the source the preview believes the document has: a
/// render's text, plus the chain's earlier edits. Swift renders about 150 ms after each
/// edit, so the next keystroke is usually planned on a render older than the newest one
/// submitted, and the checkbox rule (the latest submitted render) would refuse it. What
/// proves the belief is the document's version: it must be exactly the version the
/// chain's last applied edit produced, or the starting render's for the first edit.
struct PreviewTextEditChain {
    enum Refusal: Equatable {
        /// The render belongs to a document shown earlier, or was never submitted.
        case unknownRender
        /// A new chain must start with its first edit, and an edit must follow the last
        /// one applied.
        case outOfOrder
        /// Something other than this chain changed the document.
        case documentChanged
        /// An earlier edit of this chain was refused, so the preview's belief is wrong.
        case chainRefused
        case invalidRange
    }

    /// How many of the chain's newest results a render can still be named after.
    static let namedResultLimit = 64

    private var renderID: Int?
    private var baseVersion = 0
    private var applied = 0
    private var resultVersion = 0
    private var isRefused = false
    private var results: [(version: Int, sequence: Int)] = []

    /// Whether `edit` may be applied to a document at `documentVersion`. `renderIDs` are
    /// the renders submitted for the document since it was shown. A first edit from another
    /// render starts a new chain.
    mutating func admit(_ edit: TextEditedPayload, documentVersion: Int, renderIDs: Range<Int>) -> Refusal? {
        guard edit.offset >= 0, edit.length >= 0, edit.offset <= Int.max - edit.length, edit.sequence >= 1 else {
            return .invalidRange
        }
        guard renderIDs.contains(edit.renderID) else { return .unknownRender }
        if !isOfThisChain(edit) {
            guard edit.sequence == 1 else { return .outOfOrder }
            guard edit.version == documentVersion else { return .documentChanged }
            start(with: edit)
            return nil
        }
        if isRefused { return .chainRefused }
        guard edit.sequence == applied + 1 else { return .outOfOrder }
        guard documentVersion == resultVersion else { return .documentChanged }
        return nil
    }

    /// The admitted edit was applied and left the document at `version`.
    mutating func recordApplied(version: Int) {
        applied += 1
        resultVersion = version
        results.append((version, applied))
        if results.count > Self.namedResultLimit {
            results.removeFirst(results.count - Self.namedResultLimit)
        }
    }

    /// `edit` was refused. The preview's source is no longer the document's, so every later
    /// edit of its chain is refused and no render is named after it. That holds for a chain
    /// refused at its first edit too: the edits queued after it must find it refused, or each
    /// would have the document rendered again.
    mutating func recordRefused(_ edit: TextEditedPayload) {
        if !isOfThisChain(edit) {
            start(with: edit)
        }
        isRefused = true
    }

    private func isOfThisChain(_ edit: TextEditedPayload) -> Bool {
        edit.renderID == renderID && edit.version == baseVersion
    }

    private mutating func start(with edit: TextEditedPayload) {
        self = PreviewTextEditChain()
        renderID = edit.renderID
        baseVersion = edit.version
        resultVersion = edit.version
    }

    /// The edit whose result a render of `version` shows, for a version this chain made.
    func reference(forVersion version: Int) -> TextEditReference? {
        guard let renderID, !isRefused else { return nil }
        if let result = results.last(where: { $0.version == version }) {
            return TextEditReference(renderID: renderID, sequence: result.sequence)
        }
        return version == baseVersion ? TextEditReference(renderID: renderID, sequence: 0) : nil
    }
}
