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
@MainActor
final class AppDocumentRegistry: ObservableObject {
    var onEditorReplaceAuthorityInputChange: @MainActor (StaticString, UInt) -> Void = { fileID, line in
        UnwiredContainerHook.report(
            "AppDocumentRegistry.onEditorReplaceAuthorityInputChange",
            fileID: fileID,
            line: line
        )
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
    let workspaceMutationOperationRecoveryStore: any WorkspaceOperationRecoveryPersisting
    let workspaceMutationTextRecoveryStore: any WorkspaceMutationTextRecoveryPersisting
    let fileOperations: WorkspaceFileOperations
    let reportedTrashBookmarkAccess: any ReportedTrashBookmarkAccessing, userDefaults: UserDefaults
    let editorImageThumbnailAdapter: WorkspaceEditorImageThumbnailAdapter
    let shouldRestoreLastOpenedFile: Bool, preferences: PlainsongPreferences

    var autosaveTask: Task<Void, Never>?
    var anchoredFileSaveOverride: (@MainActor (
        String, FSLocation, WorkspaceNoFollowFileWriteExpectation
    ) throws -> WorkspaceFileWriteOutcome)?
    var workspaceScopeStarter: (URL) -> SecurityScopedResourceAccess = SecurityScopedAccess.startAccessing
    var table = ManagedSessionTable()

    var editorDocumentBindingSessions: [EditorDocumentBindingID: DocumentSession] = [:]
    var editorBindingInstallations: [EditorDocumentBindingInstallation: DocumentSession] = [:] {
        didSet { noteEditorReplaceAuthorityInputDidChange() }
    }

    var pendingEditorSourceInstallations: [EditorDocumentBindingInstallation: DocumentSession] = [:] {
        didSet { noteEditorReplaceAuthorityInputDidChange() }
    }

    var editorDocumentSourceFullComparisonCounts: [EditorDocumentSourceFullComparisonKind: Int] = [:]
    var editorDocumentSourceSynchronizers: [EditorDocumentBindingInstallation: EditorDocumentSourceSynchronizer] = [:]
    var editorInstallationWindows: [EditorDocumentBindingInstallation: RegisteredWindowState] = [:]
    var supersededEditorWriterInstallations: Set<EditorDocumentBindingInstallation> = []
    var nextExternalReloadGeneration: UInt64 = 0, workspaceMutationNamespaceDepth = 0
    var registeredWindows: [RegisteredWindowState] = []
    var workspaceRoots: [FSRootAuthority: WorkspaceRootReference] = [:]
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
            workspaceMutationOperationRecoveryLoadError = error
            workspaceMutationRecoveryLoadErrors.append(error)
        }
        do { pendingWorkspaceMutationTextRecoveryRecords = try workspaceMutationTextRecoveryStore.load() } catch {
            workspaceMutationTextRecoveryLoadFailed = true
            workspaceMutationTextRecoveryLoadError = error
            workspaceMutationRecoveryLoadErrors.append(error)
        }
    }

    deinit { autosaveTask?.cancel(); table.cancelAllTasksAndStopRetiredOwners() }

    subscript(_ session: DocumentSession) -> ManagedSessionRecord {
        get { table[session: ObjectIdentifier(session)] }
        set { table[session: ObjectIdentifier(session)] = newValue }
    }

    subscript(_ id: ObjectIdentifier) -> ManagedSessionRecord {
        get { table[session: id] }
        set { table[session: id] = newValue }
    }

    subscript(_ url: URL) -> ManagedURLRecord {
        get { table[url: url] }
        set { table[url: url] = newValue }
    }

    func noteEditorReplaceAuthorityInputDidChange(fileID: StaticString = #fileID, line: UInt = #line) {
        onEditorReplaceAuthorityInputChange(fileID, line); menuEnablementDidChange.send()
    }

    func noteMenuEnablementDidChange() {
        menuEnablementDidChange.send()
    }

    var opRecoveryStore: any WorkspaceOperationRecoveryPersisting {
        workspaceMutationOperationRecoveryStore
    }

    var textRecoveryStore: any WorkspaceMutationTextRecoveryPersisting {
        workspaceMutationTextRecoveryStore
    }

    var mutationRecoveries: [UUID: WorkspaceMutationRecoveryContext] {
        get { workspaceMutationRecoveries } _modify { yield &workspaceMutationRecoveries }
    }

    var opRecoveryRecords: [UUID: OpRecord] {
        get { workspaceMutationOperationRecoveryRecords } _modify { yield &workspaceMutationOperationRecoveryRecords }
    }

    var unpromotedTextOpIDs: Set<UUID> {
        get { workspaceMutationOperationRecoveryIDsWithUnpromotedText }
        _modify { yield &workspaceMutationOperationRecoveryIDsWithUnpromotedText }
    }

    var textRecoverySessions: [UUID: DocumentSession] {
        get { workspaceMutationTextRecoverySessions } _modify { yield &workspaceMutationTextRecoverySessions }
    }

    var pendingTextRecoveryRecords: [TextRecord] {
        get { pendingWorkspaceMutationTextRecoveryRecords }
        _modify { yield &pendingWorkspaceMutationTextRecoveryRecords }
    }

    var pendingOpRecoveryRecords: [OpRecord] {
        get { pendingWorkspaceMutationOperationRecoveryRecords }
        _modify { yield &pendingWorkspaceMutationOperationRecoveryRecords }
    }

    var recoveryLoadErrors: [Error] {
        get { workspaceMutationRecoveryLoadErrors } _modify { yield &workspaceMutationRecoveryLoadErrors }
    }

    var opRecoveryLoadError: Error? {
        get { workspaceMutationOperationRecoveryLoadError }
        _modify { yield &workspaceMutationOperationRecoveryLoadError }
    }

    var textRecoveryLoadError: Error? {
        get { workspaceMutationTextRecoveryLoadError } _modify { yield &workspaceMutationTextRecoveryLoadError }
    }

    var opRecoveryLoadFailed: Bool {
        get { workspaceMutationOperationRecoveryLoadFailed }
        set { workspaceMutationOperationRecoveryLoadFailed = newValue }
    }

    var textRecoveryLoadFailed: Bool {
        get { workspaceMutationTextRecoveryLoadFailed }
        set { workspaceMutationTextRecoveryLoadFailed = newValue }
    }
}

@MainActor
extension AppDocumentRegistry {
    func setPendingExternalText(_ value: String?, for url: URL) {
        self[url].pendingExternalText = value; noteEditorReplaceAuthorityInputDidChange()
    }

    func setPendingExternalFileVersion(_ value: ObservedRetainedFileVersion?, for url: URL) {
        self[url].pendingExternalFileVersion = value; noteEditorReplaceAuthorityInputDidChange()
    }

    func setDeferredExternalResolution(_ value: DeferredExternalChangeResolution?, for url: URL) {
        self[url].deferredExternalResolution = value; noteEditorReplaceAuthorityInputDidChange()
    }

    func setDetached(_ isDetached: Bool, for url: URL) {
        let wasDetached = self[url].isDetached; self[url].isDetached = isDetached
        noteEditorReplaceAuthorityInputDidChange()
        if wasDetached, !isDetached { table.clearCleanDetachedRecords(forStateURL: url) }
    }

    func setExternalReloadTask(_ value: ExternalReloadTask?, for id: ObjectIdentifier) {
        self[id].externalReloadTask = value; noteEditorReplaceAuthorityInputDidChange()
    }

    func setExternalDiskInspectionTask(_ value: ExternalDiskInspectionTask?, for id: ObjectIdentifier) {
        self[id].externalDiskInspectionTask = value; noteEditorReplaceAuthorityInputDidChange()
    }

    func setPendingExternalReloadApplication(_ value: PendingExternalReloadApplication?, for id: ObjectIdentifier) {
        self[id].pendingExternalReloadApplication = value; noteEditorReplaceAuthorityInputDidChange()
    }

    func setIndeterminateWrite(_ value: WorkspaceIndeterminateFileWrite?, for id: ObjectIdentifier) {
        self[id].indeterminateWrite = value; noteEditorReplaceAuthorityInputDidChange()
    }

    func setMutationWriteFence(_ value: Bool, for id: ObjectIdentifier) {
        self[id].hasMutationWriteFence = value; noteEditorReplaceAuthorityInputDidChange()
    }

    func setIndeterminateMutation(_ value: Bool, for id: ObjectIdentifier) {
        self[id].hasIndeterminateMutation = value; noteEditorReplaceAuthorityInputDidChange()
    }

    func cancelExternalReloadTask(for id: ObjectIdentifier) {
        let task = self[id].externalReloadTask; self[id].externalReloadTask = nil
        noteEditorReplaceAuthorityInputDidChange(); task?.task.cancel()
    }

    func cancelExternalDiskInspectionTask(for id: ObjectIdentifier) {
        let task = self[id].externalDiskInspectionTask; self[id].externalDiskInspectionTask = nil
        noteEditorReplaceAuthorityInputDidChange(); task?.task.cancel()
    }

    func cancelTextRecoveryTask(for id: ObjectIdentifier) {
        let task = self[id].textRecoveryTask; self[id].textRecoveryTask = nil; task?.cancel()
    }

    func clearAllMutationWriteFences() {
        for id in Array(table.sessions.keys)
            where self[id].hasMutationWriteFence
        {
            self[id].hasMutationWriteFence = false
        }
        noteEditorReplaceAuthorityInputDidChange()
    }

    func pruneRetainedState(keepingURLs retainedURLs: Set<URL>, keepingSessions retainedIDs: Set<ObjectIdentifier>) {
        for url in Array(table.urls.keys) where !retainedURLs.contains(url) {
            let wasDetached = self[url].isDetached; self[url].clearExternalState()
            if wasDetached { table.clearCleanDetachedRecords(forStateURL: url) }
        }
        for id in Array(table.sessions.keys) where !retainedIDs.contains(id) {
            self[id].clearRetainedOwnership()
        }
        noteEditorReplaceAuthorityInputDidChange()
    }

    func clearExactURLState(matching target: URL, matcher: (URL, URL) -> Bool = { $0.matchesPath($1) }) {
        for url in Array(table.urls.keys) where matcher(url, target) {
            let wasDetached = self[url].isDetached; var rec = self[url]
            rec.warmSession = nil; rec.retiredSession = nil; rec.clearExternalState(); self[url] = rec
            if wasDetached { table.clearCleanDetachedRecords(forStateURL: url) }
        }
        noteEditorReplaceAuthorityInputDidChange()
    }

    func exactURLRecord(matching target: URL,
                        matcher: (URL, URL) -> Bool = { $0.matchesPath($1) }) -> ManagedURLRecord?
    {
        table.urls.first { matcher($0.key, target) }?.value
    }

    // MARK: Windows, Inventories & Warm Cache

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
        connectedWindows
            .contains { $0.shownSession === session }
    }

    func sessions(from sources: [RegistrySessionSource]) -> [DocumentSession] {
        var seen: Set<ObjectIdentifier> = []; var result: [DocumentSession] = []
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
                append(mutationRecoveries.values.flatMap(\.remainingSessions)); append(textRecoverySessions.values)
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
