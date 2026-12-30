import Combine
import EditorKit
import Foundation
import MarkdownCore
import WorkspaceKit

struct RegisteredWindowState { weak var window: WindowState? }

enum RegistrySessionSource {
    case windowDocuments, fileBackedWindowDocuments, warmCache, retired
    case editorBindings, editorInstallations, mutationRecovery, textRecovery
    static let allManaged: [Self] = [
        .windowDocuments, .warmCache, .retired, .editorBindings, .editorInstallations, .mutationRecovery,
    ]
}

/// File-scoped and app-global state (`docs/window-state-gates.md` §3.2, §3.4 I1–I6).
@MainActor final class AppDocumentRegistry: ObservableObject {
    var onEditorReplaceAuthorityInputChange: @MainActor (StaticString, UInt) -> Void = {
        UnwiredContainerHook.report("AppDocumentRegistry.onEditorReplaceAuthorityInputChange", fileID: $0, line: $1)
    }

    let replaceAuthority = EditorReplaceAuthorityState(), menuEnablementDidChange = PassthroughSubject<Void, Never>()
    var isSaving = false, didAttemptRestore = false, isWYSIWYGMechanismHealthy = true
    @Published var recentItemURLs: [URL] = []
    @Published var workspaceMutationReconciliationPrompt: WorkspaceMutationReconciliationPrompt?
    @Published var fileWriteArtifactNotices: [FileWriteArtifactNotice] = []
    @Published var workspaceTrashCleanupNotices: [WorkspaceTrashCleanupNotice] = []

    let fileStore: MarkdownFileStore, coherentFileReader: any WorkspaceCoherentFileReading
    let externalReloadApplicationPreparer: any ExternalReloadApplicationPreparing
    let lastOpenedFileStore: any LastOpenedFilePersisting, recentItemStore: any RecentItemPersisting
    let directoryScanner: any WorkspaceDirectoryScanning
    let workspaceSearchStreamProvider: any WorkspaceSearchStreamProviding
    let workspaceSearchLimits: WorkspaceSearchLimits, workspaceSearchDebounceNanoseconds: UInt64
    let fileOperations: WorkspaceFileOperations
    let workspaceMutationOperationRecoveryStore: any WorkspaceOperationRecoveryPersisting
    let workspaceMutationTextRecoveryStore: any WorkspaceMutationTextRecoveryPersisting
    let reportedTrashBookmarkAccess: any ReportedTrashBookmarkAccessing, userDefaults: UserDefaults
    let editorImageThumbnailAdapter: WorkspaceEditorImageThumbnailAdapter
    let shouldRestoreLastOpenedFile: Bool, preferences: PlainsongPreferences

    var autosaveTask: Task<Void, Never>?
    var anchoredFileSaveOverride: (@MainActor (
        String, FSLocation, WorkspaceNoFollowFileWriteExpectation
    ) throws -> WorkspaceFileWriteOutcome)?
    var workspaceScopeStarter: (URL) -> SecurityScopedResourceAccess = SecurityScopedAccess.startAccessing
    var table = ManagedSessionTable()

    var editorDocumentBindingSessions: [EditorBindID: DocumentSession] = [:]
    var editorBindingInstallations: [EditorBindInst: DocumentSession] = [:] {
        didSet { noteEditorReplaceAuthorityInputDidChange() }
    }

    var pendingEditorSourceInstallations: [EditorBindInst: DocumentSession] = [:] {
        didSet { noteEditorReplaceAuthorityInputDidChange() }
    }

    var editorDocumentSourceFullComparisonCounts: [EditorDocumentSourceFullComparisonKind: Int] = [:]
    var editorDocumentSourceSynchronizers: [EditorBindInst: EditorDocumentSourceSynchronizer] = [:]
    var editorInstallationWindows: [EditorBindInst: RegisteredWindowState] = [:]
    var supersededEditorWriterInstallations: Set<EditorBindInst> = []
    var nextExternalReloadGeneration: UInt64 = 0, workspaceMutationNamespaceDepth = 0
    var registeredWindows: [RegisteredWindowState] = [], workspaceRoots: [FSRootAuthority: WorkspaceRootReference] = [:]
    var activeImageInsertions: [UUID: (window: RegisteredWindowState, rootURL: URL)] = [:]
    var sessionPolicy = WorkspaceSessionLRUPolicy(limit: 8)

    // swiftlint:disable identifier_name
    var workspaceMutationRecoveries: [UUID: WorkspaceMutationRecoveryContext] = [:]
    var workspaceMutationOperationRecoveryRecords: [UUID: OpRecord] = [:]
    var workspaceMutationOperationRecoveryIDsWithUnpromotedText: Set<UUID> = []
    var workspaceMutationTextRecoverySessions: [UUID: DocumentSession] = [:]
    var pendingWorkspaceMutationTextRecoveryRecords: [TextRecord] = []
    var pendingWorkspaceMutationOperationRecoveryRecords: [OpRecord] = []
    var workspaceMutationRecoveryLoadErrors: [Error] = []
    var workspaceMutationOperationRecoveryLoadError: Error?
    var workspaceMutationTextRecoveryLoadError: Error?
    @Published var workspaceMutationOperationRecoveryLoadFailed = false
    @Published var workspaceMutationTextRecoveryLoadFailed = false
    // swiftlint:enable identifier_name

    init(
        fileStore: MarkdownFileStore, coherentFileReader: any WorkspaceCoherentFileReading,
        externalReloadApplicationPreparer: any ExternalReloadApplicationPreparing,
        lastOpenedFileStore: any LastOpenedFilePersisting, recentItemStore: any RecentItemPersisting,
        directoryScanner: any WorkspaceDirectoryScanning,
        workspaceSearchStreamProvider: any WorkspaceSearchStreamProviding,
        workspaceSearchLimits: WorkspaceSearchLimits, workspaceSearchDebounceNanoseconds: UInt64,
        editorImageThumbnailAdapter: WorkspaceEditorImageThumbnailAdapter, fileOperations: WorkspaceFileOperations,
        workspaceMutationOperationRecoveryStore: any WorkspaceOperationRecoveryPersisting,
        workspaceMutationTextRecoveryStore: any WorkspaceMutationTextRecoveryPersisting,
        reportedTrashBookmarkAccess: any ReportedTrashBookmarkAccessing,
        shouldRestoreLastOpenedFile: Bool, userDefaults: UserDefaults, preferences: PlainsongPreferences
    ) {
        self.fileStore = fileStore; self.coherentFileReader = coherentFileReader
        self.externalReloadApplicationPreparer = externalReloadApplicationPreparer
        self.lastOpenedFileStore = lastOpenedFileStore; self.recentItemStore = recentItemStore
        self.directoryScanner = directoryScanner; self.workspaceSearchStreamProvider = workspaceSearchStreamProvider
        self.workspaceSearchLimits = workspaceSearchLimits
        self.workspaceSearchDebounceNanoseconds = workspaceSearchDebounceNanoseconds
        self.editorImageThumbnailAdapter = editorImageThumbnailAdapter; self.fileOperations = fileOperations
        self.workspaceMutationOperationRecoveryStore = workspaceMutationOperationRecoveryStore
        self.workspaceMutationTextRecoveryStore = workspaceMutationTextRecoveryStore
        self.reportedTrashBookmarkAccess = reportedTrashBookmarkAccess; self.userDefaults = userDefaults
        self.shouldRestoreLastOpenedFile = shouldRestoreLastOpenedFile; self.preferences = preferences
        recentItemURLs = (try? recentItemStore.restore()) ?? []
        do { pendingWorkspaceMutationOperationRecoveryRecords = try workspaceMutationOperationRecoveryStore.load()
        } catch {
            workspaceMutationOperationRecoveryLoadFailed = true
            workspaceMutationOperationRecoveryLoadError = error; workspaceMutationRecoveryLoadErrors.append(error)
        }
        do { pendingWorkspaceMutationTextRecoveryRecords = try workspaceMutationTextRecoveryStore.load() } catch {
            workspaceMutationTextRecoveryLoadFailed = true
            workspaceMutationTextRecoveryLoadError = error; workspaceMutationRecoveryLoadErrors.append(error)
        }
    }

    deinit { autosaveTask?.cancel(); table.cancelAllTasksAndStopRetiredOwners() }

    subscript(_ session: DocumentSession) -> ManagedSessionRecord {
        get { table[session: ObjectIdentifier(session)] } set { table[session: ObjectIdentifier(session)] = newValue }
    }

    subscript(_ id: ObjectIdentifier) -> ManagedSessionRecord {
        get { table[session: id] } set { table[session: id] = newValue }
    }

    subscript(_ url: URL) -> ManagedURLRecord {
        get { table[url: url] } set { table[url: url] = newValue }
    }

    func noteEditorReplaceAuthorityInputDidChange(fileID: StaticString = #fileID, line: UInt = #line) {
        onEditorReplaceAuthorityInputChange(fileID, line); menuEnablementDidChange.send()
    }

    func noteMenuEnablementDidChange() {
        menuEnablementDidChange.send()
    }

    func set<V>(_ kp: WritableKeyPath<ManagedSessionRecord, V>, _ value: V, for id: ObjectIdentifier) {
        self[id][keyPath: kp] = value; noteEditorReplaceAuthorityInputDidChange()
    }

    func set<V>(_ kp: WritableKeyPath<ManagedURLRecord, V>, _ value: V, for url: URL) {
        self[url][keyPath: kp] = value; noteEditorReplaceAuthorityInputDidChange()
    }

    func setDetached(_ isDetached: Bool, for url: URL) {
        let wasDetached = self[url].isDetached; set(\.isDetached, isDetached, for: url)
        if wasDetached, !isDetached { table.clearCleanDetachedRecords(forStateURL: url) }
    }

    func cancelExternalReloadTask(for id: ObjectIdentifier) {
        let task = self[id].externalReloadTask; set(\.externalReloadTask, nil, for: id); task?.task.cancel()
    }

    func cancelExternalDiskInspectionTask(for id: ObjectIdentifier) {
        let task = self[id].externalDiskInspectionTask
        set(\.externalDiskInspectionTask, nil, for: id); task?.task.cancel()
    }

    func cancelTextRecoveryTask(for id: ObjectIdentifier) {
        let task = self[id].textRecoveryTask; self[id].textRecoveryTask = nil; task?.cancel()
    }

    func pruneRetainedState(keepingURLs retainedURLs: Set<URL>, keepingSessions retainedIDs: Set<ObjectIdentifier>) {
        for url in Array(table.urls.keys) where !retainedURLs.contains(url) {
            let wasDetached = self[url].isDetached; self[url].clearExternalState()
            if wasDetached { table.clearCleanDetachedRecords(forStateURL: url) }
        }
        for id in Array(table.sessions.keys) where !retainedIDs.contains(id) {
            var rec = self[id]; rec.anchoredFileBinding = nil; rec.unanchoredOwnershipProof = nil
            rec.imageAssetAuthority = nil; rec.indeterminateWrite = nil; rec.indeterminateWriteContext = nil
            rec.hasIndeterminateMutation = false; self[id] = rec
        }
        noteEditorReplaceAuthorityInputDidChange()
    }

    func exactURLRecord(
        matching target: URL, matcher: (URL, URL) -> Bool = { $0.matchesPath($1) }
    ) -> ManagedURLRecord? {
        table.urls.first { matcher($0.key, target) }?.value
    }

    func register(_ window: WindowState) {
        unregister(window); registeredWindows.append(RegisteredWindowState(window: window))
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
        var seen: Set<ObjectIdentifier> = [], result: [DocumentSession] = []
        func append(_ cands: some Sequence<DocumentSession>) {
            for ses in cands where seen.insert(ObjectIdentifier(ses)).inserted {
                result.append(ses)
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
                append(workspaceMutationRecoveries.values.flatMap(\.remainingSessions))
                append(workspaceMutationTextRecoverySessions.values)
            case .textRecovery: append(workspaceMutationTextRecoverySessions.values)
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

    func isWarmSession(_ session: DocumentSession, at url: URL) -> Bool {
        self[url].warmSession === session
    }

    func isWarmSession(_ session: DocumentSession) -> Bool {
        table.urls.values.contains { $0.warmSession === session }
    }

    func warmSessionURLs(for session: DocumentSession) -> [URL] {
        table.urls.compactMap { $0.value.warmSession === session ? $0.key : nil }
    }

    var warmSessionEntries: [(url: URL, session: DocumentSession)] {
        table.urls.compactMap { url, rec in rec.warmSession.map { (url, $0) } }
    }
}
