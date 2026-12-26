import Combine
import EditorKit
import Foundation
import MarkdownCore
import WorkspaceKit

/// File-scoped and app-global state (`docs/window-state-gates.md` §3.2, §3.4 I1–I6).
@MainActor
final class AppDocumentRegistry: ObservableObject {
    var onEditorReplaceAuthorityInputChange: @MainActor (StaticString, UInt) -> Void = { fileID, line in
        UnwiredContainerHook.report(
            "AppDocumentRegistry.onEditorReplaceAuthorityInputChange", fileID: fileID, line: line
        )
    }

    let replaceAuthority = EditorReplaceAuthorityState()
    var isSaving = false
    let menuEnablementDidChange = PassthroughSubject<Void, Never>()
    @Published var recentItemURLs: [URL] = []
    @Published var workspaceMutationReconciliationPrompt: WorkspaceMutationReconciliationPrompt?
    @Published var fileWriteArtifactNotices: [FileWriteArtifactNotice] = []
    @Published var workspaceTrashCleanupNotices: [WorkspaceTrashCleanupNotice] = []

    let fileStore: MarkdownFileStore
    let coherentFileReader: any WorkspaceCoherentFileReading
    let externalReloadApplicationPreparer: any ExternalReloadApplicationPreparing
    let lastOpenedFileStore: any LastOpenedFilePersisting
    let recentItemStore: any RecentItemPersisting
    let directoryScanner: any WorkspaceDirectoryScanning
    let workspaceSearchStreamProvider: any WorkspaceSearchStreamProviding
    let workspaceSearchLimits: WorkspaceSearchLimits
    let workspaceSearchDebounceNanoseconds: UInt64
    let fileOperations: WorkspaceFileOperations
    let opRecoveryStore: any WorkspaceOperationRecoveryPersisting
    let textRecoveryStore: any WorkspaceMutationTextRecoveryPersisting
    let reportedTrashBookmarkAccess: any ReportedTrashBookmarkAccessing
    let userDefaults: UserDefaults
    let editorImageThumbnailAdapter: WorkspaceEditorImageThumbnailAdapter
    let shouldRestoreLastOpenedFile: Bool
    let preferences: PlainsongPreferences

    var autosaveTask: Task<Void, Never>?
    var anchoredFileSaveOverride: (@MainActor (
        String, WorkspaceFileSystemLocation, WorkspaceNoFollowFileWriteExpectation
    ) throws -> WorkspaceFileWriteOutcome)?
    var didAttemptRestore = false
    var isWYSIWYGMechanismHealthy = true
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
    var nextExternalReloadGeneration: UInt64 = 0

    var registeredWindows: [RegisteredWindowState] = []
    var workspaceRoots: [WorkspaceFileSystemRootAuthority: WorkspaceRootReference] = [:]
    var activeImageInsertions: [UUID: (window: RegisteredWindowState, rootURL: URL)] = [:]
    var sessionPolicy = WorkspaceSessionLRUPolicy(limit: 8)
    var workspaceMutationNamespaceDepth = 0

    var mutationRecoveries: [UUID: WorkspaceMutationRecoveryContext] = [:]
    var opRecoveryRecords: [UUID: WorkspaceMutationOperationRecoveryRecord] = [:]
    var unpromotedTextOpIDs: Set<UUID> = []
    var textRecoverySessions: [UUID: DocumentSession] = [:]
    var pendingTextRecoveryRecords: [WorkspaceMutationTextRecoveryRecord] = []
    var pendingOpRecoveryRecords: [WorkspaceMutationOperationRecoveryRecord] = []
    var recoveryLoadErrors: [Error] = []
    var opRecoveryLoadError: Error?
    var textRecoveryLoadError: Error?
    @Published var opRecoveryLoadFailed = false
    @Published var textRecoveryLoadFailed = false

    init(
        fileStore: MarkdownFileStore,
        coherentFileReader: any WorkspaceCoherentFileReading,
        externalReloadApplicationPreparer: any ExternalReloadApplicationPreparing,
        lastOpenedFileStore: any LastOpenedFilePersisting,
        recentItemStore: any RecentItemPersisting,
        directoryScanner: any WorkspaceDirectoryScanning,
        workspaceSearchStreamProvider: any WorkspaceSearchStreamProviding,
        workspaceSearchLimits: WorkspaceSearchLimits,
        workspaceSearchDebounceNanoseconds: UInt64,
        editorImageThumbnailAdapter: WorkspaceEditorImageThumbnailAdapter,
        fileOperations: WorkspaceFileOperations,
        workspaceMutationOperationRecoveryStore: any WorkspaceOperationRecoveryPersisting,
        workspaceMutationTextRecoveryStore: any WorkspaceMutationTextRecoveryPersisting,
        reportedTrashBookmarkAccess: any ReportedTrashBookmarkAccessing,
        shouldRestoreLastOpenedFile: Bool,
        userDefaults: UserDefaults,
        preferences: PlainsongPreferences
    ) {
        self.fileStore = fileStore
        self.coherentFileReader = coherentFileReader
        self.externalReloadApplicationPreparer = externalReloadApplicationPreparer
        self.lastOpenedFileStore = lastOpenedFileStore
        self.recentItemStore = recentItemStore
        self.directoryScanner = directoryScanner
        self.workspaceSearchStreamProvider = workspaceSearchStreamProvider
        self.workspaceSearchLimits = workspaceSearchLimits
        self.workspaceSearchDebounceNanoseconds = workspaceSearchDebounceNanoseconds
        self.editorImageThumbnailAdapter = editorImageThumbnailAdapter
        self.fileOperations = fileOperations
        opRecoveryStore = workspaceMutationOperationRecoveryStore
        textRecoveryStore = workspaceMutationTextRecoveryStore
        self.reportedTrashBookmarkAccess = reportedTrashBookmarkAccess
        self.userDefaults = userDefaults
        self.shouldRestoreLastOpenedFile = shouldRestoreLastOpenedFile
        self.preferences = preferences
        recentItemURLs = (try? recentItemStore.restore()) ?? []
        do { pendingOpRecoveryRecords = try opRecoveryStore.load() } catch {
            opRecoveryLoadFailed = true
            opRecoveryLoadError = error
            recoveryLoadErrors.append(error)
        }
        do { pendingTextRecoveryRecords = try textRecoveryStore.load() } catch {
            textRecoveryLoadFailed = true
            textRecoveryLoadError = error
            recoveryLoadErrors.append(error)
        }
    }

    deinit {
        autosaveTask?.cancel()
        table.cancelAllTasksAndStopRetiredOwners()
    }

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
        onEditorReplaceAuthorityInputChange(fileID, line)
        menuEnablementDidChange.send()
    }

    func noteMenuEnablementDidChange() {
        menuEnablementDidChange.send()
    }
}

// MARK: - O(1) ManagedSessionTable Mutators with Invariant Notifications

@MainActor
extension AppDocumentRegistry {
    func setPendingExternalText(_ value: String?, for url: URL) {
        self[url].pendingExternalText = value
        noteEditorReplaceAuthorityInputDidChange()
    }

    func setPendingExternalFileVersion(_ value: ObservedRetainedFileVersion?, for url: URL) {
        self[url].pendingExternalFileVersion = value
        noteEditorReplaceAuthorityInputDidChange()
    }

    func setDeferredExternalResolution(_ value: DeferredExternalChangeResolution?, for url: URL) {
        self[url].deferredExternalResolution = value
        noteEditorReplaceAuthorityInputDidChange()
    }

    func setDetached(_ isDetached: Bool, for url: URL) {
        let wasDetached = self[url].isDetached
        self[url].isDetached = isDetached
        noteEditorReplaceAuthorityInputDidChange()
        if wasDetached, !isDetached { table.clearCleanDetachedRecords(forStateURL: url) }
    }

    func setExternalReloadTask(_ value: ExternalReloadTask?, for id: ObjectIdentifier) {
        self[id].externalReloadTask = value
        noteEditorReplaceAuthorityInputDidChange()
    }

    func setExternalDiskInspectionTask(_ value: ExternalDiskInspectionTask?, for id: ObjectIdentifier) {
        self[id].externalDiskInspectionTask = value
        noteEditorReplaceAuthorityInputDidChange()
    }

    func setPendingExternalReloadApplication(_ value: PendingExternalReloadApplication?, for id: ObjectIdentifier) {
        self[id].pendingExternalReloadApplication = value
        noteEditorReplaceAuthorityInputDidChange()
    }

    func setIndeterminateWrite(_ value: WorkspaceIndeterminateFileWrite?, for id: ObjectIdentifier) {
        self[id].indeterminateWrite = value
        noteEditorReplaceAuthorityInputDidChange()
    }

    func setMutationWriteFence(_ value: Bool, for id: ObjectIdentifier) {
        self[id].hasMutationWriteFence = value
        noteEditorReplaceAuthorityInputDidChange()
    }

    func setIndeterminateMutation(_ value: Bool, for id: ObjectIdentifier) {
        self[id].hasIndeterminateMutation = value
        noteEditorReplaceAuthorityInputDidChange()
    }

    func cancelExternalReloadTask(for id: ObjectIdentifier) {
        let task = self[id].externalReloadTask
        self[id].externalReloadTask = nil
        noteEditorReplaceAuthorityInputDidChange()
        task?.task.cancel()
    }

    func cancelExternalDiskInspectionTask(for id: ObjectIdentifier) {
        let task = self[id].externalDiskInspectionTask
        self[id].externalDiskInspectionTask = nil
        noteEditorReplaceAuthorityInputDidChange()
        task?.task.cancel()
    }

    func cancelTextRecoveryTask(for id: ObjectIdentifier) {
        let task = self[id].textRecoveryTask
        self[id].textRecoveryTask = nil
        task?.cancel()
    }

    func clearAllMutationWriteFences() {
        for id in Array(table.sessions.keys) where self[id].hasMutationWriteFence {
            self[id].hasMutationWriteFence = false
        }
        noteEditorReplaceAuthorityInputDidChange()
    }

    func pruneRetainedState(keepingURLs retainedURLs: Set<URL>, keepingSessions retainedIDs: Set<ObjectIdentifier>) {
        for url in Array(table.urls.keys) where !retainedURLs.contains(url) {
            let wasDetached = self[url].isDetached
            self[url].clearExternalState()
            if wasDetached { table.clearCleanDetachedRecords(forStateURL: url) }
        }
        for id in Array(table.sessions.keys) where !retainedIDs.contains(id) {
            self[id].clearRetainedOwnership()
        }
        noteEditorReplaceAuthorityInputDidChange()
    }

    func clearExactURLState(matching target: URL, matcher: (URL, URL) -> Bool = { $0.matchesPath($1) }) {
        for url in Array(table.urls.keys) where matcher(url, target) {
            let wasDetached = self[url].isDetached
            var record = self[url]
            record.warmSession = nil
            record.retiredSession = nil
            record.clearExternalState()
            self[url] = record
            if wasDetached { table.clearCleanDetachedRecords(forStateURL: url) }
        }
        noteEditorReplaceAuthorityInputDidChange()
    }

    func exactURLRecord(matching target: URL,
                        matcher: (URL, URL) -> Bool = { $0.matchesPath($1) }) -> ManagedURLRecord?
    {
        table.urls.first { matcher($0.key, target) }?.value
    }
}
