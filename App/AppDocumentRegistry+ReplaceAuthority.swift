import EditorKit
import Foundation
import MarkdownCore

/// Whether a changed registry input is about `session`, given with its state URL. The Replace
/// authority generation moves past a current plan only when the plan's session is mentioned.
typealias EditorReplaceAuthorityMention = (_ session: DocumentSession, _ stateURL: URL?) -> Bool

/// The `didSet` hooks of the registry's Replace authority inputs. Each takes the hooked
/// property's own `#fileID`/`#line`.
@MainActor
extension AppDocumentRegistry {
    /// Every live editor has an entry, so a session is mentioned only when an installation of
    /// its own was added, removed or moved to another session.
    func noteInstallationsDidChange(
        from old: [EditorDocumentBindingInstallation: DocumentSession],
        to new: [EditorDocumentBindingInstallation: DocumentSession],
        fileID: StaticString = #fileID,
        line: UInt = #line
    ) {
        noteEditorReplaceAuthorityInputDidChange(fileID: fileID, line: line) { session, _ in
            old.filter { $0.value === session }.keys != new.filter { $0.value === session }.keys
        }
    }

    // An entry of the other inputs refuses Replace for its session. Every entry held before or
    // now counts, changed or not: a session that keeps one is refused anyway.

    func noteFenceDidChange(
        from old: some Collection<ObjectIdentifier>,
        to new: some Collection<ObjectIdentifier>,
        fileID: StaticString = #fileID,
        line: UInt = #line
    ) {
        noteEditorReplaceAuthorityInputDidChange(fileID: fileID, line: line) { session, _ in
            let identity = ObjectIdentifier(session)
            return old.contains(identity) || new.contains(identity)
        }
    }

    func noteFenceDidChange(
        from old: some Collection<DocumentSession>,
        to new: some Collection<DocumentSession>,
        fileID: StaticString = #fileID,
        line: UInt = #line
    ) {
        noteEditorReplaceAuthorityInputDidChange(fileID: fileID, line: line) { session, _ in
            old.contains { $0 === session } || new.contains { $0 === session }
        }
    }

    /// An entry for a state URL cannot refuse a session that has none.
    func noteFenceDidChange(
        from old: some Collection<URL>,
        to new: some Collection<URL>,
        fileID: StaticString = #fileID,
        line: UInt = #line
    ) {
        noteEditorReplaceAuthorityInputDidChange(fileID: fileID, line: line) { _, stateURL in
            stateURL.map { old.contains($0) || new.contains($0) } ?? false
        }
    }

    /// Every registry Replace-authority input that `canSave` also reads (pending external
    /// text and versions, detached URLs, reload tasks, pending editor sources) lands here, so
    /// Save enablement re-reads them too. `MenuBarState` drops an unchanged snapshot.
    private func noteEditorReplaceAuthorityInputDidChange(
        fileID: StaticString,
        line: UInt,
        mentions: EditorReplaceAuthorityMention
    ) {
        onEditorReplaceAuthorityInputChange(mentions, fileID, line)
        menuEnablementDidChange.send()
    }
}
