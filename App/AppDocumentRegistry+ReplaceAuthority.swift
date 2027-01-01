import EditorKit
import Foundation
import MarkdownCore

/// Whether a changed registry input is about `session`, given with its state URL. The Replace
/// authority generation moves past a current plan only when the plan's session is mentioned.
typealias EditorReplaceAuthorityMention = (_ session: DocumentSession, _ stateURL: URL?) -> Bool

/// The hooks of the registry's Replace authority inputs. Each takes the changed input's own
/// `#fileID`/`#line`.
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

    // An entry of the other inputs refuses Replace for its session, so every entry held before
    // or now is mentioned. Clearing an entry that was not there mentions nothing.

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
        sessions: [ObjectIdentifier] = [],
        urls: [URL] = [],
        fileID: StaticString = #fileID,
        line: UInt = #line
    ) {
        noteEditorReplaceAuthorityInputDidChange(fileID: fileID, line: line) { session, stateURL in
            sessions.contains(ObjectIdentifier(session)) || stateURL.map(urls.contains) == true
        }
    }

    func setFence<Value>(
        _ keyPath: WritableKeyPath<ManagedSessionRecord, Value?>,
        _ value: Value?,
        for id: ObjectIdentifier,
        fileID: StaticString = #fileID,
        line: UInt = #line
    ) {
        let isMentioned = value != nil || table[session: id][keyPath: keyPath] != nil
        table[session: id][keyPath: keyPath] = value
        noteFenceDidChange(sessions: isMentioned ? [id] : [], fileID: fileID, line: line)
    }

    func setFence(
        _ keyPath: WritableKeyPath<ManagedSessionRecord, Bool>,
        _ value: Bool,
        for id: ObjectIdentifier,
        fileID: StaticString = #fileID,
        line: UInt = #line
    ) {
        let isMentioned = value || table[session: id][keyPath: keyPath]
        table[session: id][keyPath: keyPath] = value
        noteFenceDidChange(sessions: isMentioned ? [id] : [], fileID: fileID, line: line)
    }

    func setFence<Value>(
        _ keyPath: WritableKeyPath<ManagedURLRecord, Value?>,
        _ value: Value?,
        for url: URL,
        fileID: StaticString = #fileID,
        line: UInt = #line
    ) {
        let isMentioned = value != nil || table[url: url][keyPath: keyPath] != nil
        table[url: url][keyPath: keyPath] = value
        noteFenceDidChange(urls: isMentioned ? [url] : [], fileID: fileID, line: line)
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
