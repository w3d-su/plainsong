import Foundation
import MarkdownCore

/// A connected window, held weakly so the registry never keeps a closed window alive.
struct RegisteredWindowState {
    weak var window: WindowState?
}

enum RegistrySessionSource {
    case windowDocuments, fileBackedWindowDocuments, warmCache, retired
    case editorBindings, editorInstallations, mutationRecovery, textRecovery

    static let allManaged: [Self] = [
        .windowDocuments, .warmCache, .retired, .editorBindings, .editorInstallations, .mutationRecovery,
    ]
}

@MainActor
extension AppDocumentRegistry {
    func register(_ window: WindowState) {
        registeredWindows.removeAll { $0.window == nil || $0.window === window }
        registeredWindows.append(RegisteredWindowState(window: window))
    }

    func unregister(_ window: WindowState) {
        registeredWindows.removeAll { $0.window == nil || $0.window === window }
    }

    var connectedWindows: [WindowState] {
        registeredWindows.compactMap(\.window)
    }

    func isShownByAnyWindow(_ session: DocumentSession) -> Bool {
        connectedWindows.contains { $0.shownSession === session }
    }

    func sessions(from sources: [RegistrySessionSource]) -> [DocumentSession] {
        var seen: Set<ObjectIdentifier> = []
        var result: [DocumentSession] = []
        func append(_ candidates: some Sequence<DocumentSession>) {
            for session in candidates where seen.insert(ObjectIdentifier(session)).inserted {
                result.append(session)
            }
        }
        for source in sources {
            switch source {
            case .windowDocuments: append(connectedWindows.map(\.shownSession))
            case .fileBackedWindowDocuments: append(connectedWindows.map(\.shownSession).filter { $0.fileURL != nil })
            case .warmCache: append(table.urls.values.compactMap(\.warmSession))
            case .retired: append(table.urls.values.compactMap { $0.retiredSession?.session })
            case .editorBindings: append(editorDocumentBindingSessions.values)
            case .editorInstallations: append(editorBindingInstallations.values)
            case .mutationRecovery:
                append(mutationRecoveries.values.flatMap(\.remainingSessions))
                append(textRecoverySessions.values)
            case .textRecovery: append(textRecoverySessions.values)
            }
        }
        return result
    }

    func contains(_ session: DocumentSession, in sources: [RegistrySessionSource]) -> Bool {
        sessions(from: sources).contains { $0 === session }
    }

    func warmSession(at url: URL) -> DocumentSession? {
        self[url].warmSession
    }

    func setWarmSession(_ session: DocumentSession?, at url: URL) {
        self[url].warmSession = session
    }

    func removeWarmSession(_ session: DocumentSession, at url: URL) {
        if self[url].warmSession === session { self[url].warmSession = nil }
    }

    func removeAllWarmSessions() {
        table.clearAllWarmSessions()
    }

    func isWarmSession(_ session: DocumentSession, at url: URL) -> Bool {
        self[url].warmSession === session
    }

    func isWarmSession(_ session: DocumentSession) -> Bool {
        table.urls.values.contains { $0.warmSession === session }
    }

    var warmSessionURLs: [URL] {
        table.urls.compactMap { $0.value.warmSession != nil ? $0.key : nil }
    }

    func warmSessionURLs(for session: DocumentSession) -> [URL] {
        table.urls.compactMap { $0.value.warmSession === session ? $0.key : nil }
    }

    var warmSessionEntries: [(url: URL, session: DocumentSession)] {
        table.urls.compactMap { url, rec in rec.warmSession.map { (url, $0) } }
    }
}
