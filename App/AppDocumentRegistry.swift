import Combine
import EditorKit
import Foundation
import MarkdownCore
import WorkspaceKit

/// File-scoped and app-global state (`docs/window-state-gates.md` §3.2, §3.4 I1–I6).
///
/// Consolidates the 24 former parallel per-session / per-URL dictionaries into
/// `ManagedSessionTable` (`sessions` + `urls`) while preserving exact Replace-authority and
/// menu-enablement notifications on every mutation.
@MainActor
final class AppDocumentRegistry: ObservableObject {
    var onEditorReplaceAuthorityInputChange: @MainActor (
        EditorReplaceAuthorityMention, StaticString, UInt
    ) -> Void = { _, fileID, line in
        UnwiredContainerHook.report(
            "AppDocumentRegistry.onEditorReplaceAuthorityInputChange",
            fileID: fileID,
            line: line
        )
    }

    /// One monotonic generation for every window's Find host (§3.2 `editorFindHost` row).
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
    let workspaceMutationOperationRecoveryStore: any WorkspaceOperationRecoveryPersisting
    let workspaceMutationTextRecoveryStore: any WorkspaceMutationTextRecoveryPersisting
    let reportedTrashBookmarkAccess: any ReportedTrashBookmarkAccessing
    let userDefaults: UserDefaults
    let editorImageThumbnailAdapter: WorkspaceEditorImageThumbnailAdapter
    let shouldRestoreLastOpenedFile: Bool
    let preferences: PlainsongPreferences

    var autosaveTask: Task<Void, Never>?
    /// Deterministic test seam for typed anchored-save outcomes.
    var anchoredFileSaveOverride: (@MainActor (
        String, WorkspaceFileSystemLocation, WorkspaceNoFollowFileWriteExpectation
    ) throws -> WorkspaceFileWriteOutcome)?
    var didAttemptRestore = false
    var isWYSIWYGMechanismHealthy = true
    var workspaceScopeStarter: (URL) -> SecurityScopedResourceAccess = SecurityScopedAccess.startAccessing

    /// Unified per-session & per-URL state (replaces 24 parallel dictionaries).
    var table = ManagedSessionTable()

    /// Editor installation & multi-window registry maps.
    var editorDocumentBindingSessions: [EditorDocumentBindingID: DocumentSession] = [:]
    var editorBindingInstallations: [EditorDocumentBindingInstallation: DocumentSession] = [:] {
        didSet { noteInstallationsDidChange(from: oldValue, to: editorBindingInstallations) }
    }

    var pendingEditorSourceInstallations: [EditorDocumentBindingInstallation: DocumentSession] = [:] {
        didSet { noteFenceDidChange(from: oldValue.values, to: pendingEditorSourceInstallations.values) }
    }

    var editorDocumentSourceFullComparisonCounts: [EditorDocumentSourceFullComparisonKind: Int] = [:]
    var editorDocumentSourceSynchronizers: [EditorDocumentBindingInstallation: EditorDocumentSourceSynchronizer] = [:]
    var editorInstallationWindows: [EditorDocumentBindingInstallation: RegisteredWindowState] = [:]
    var supersededEditorWriterInstallations: Set<EditorDocumentBindingInstallation> = []
    var nextExternalReloadGeneration: UInt64 = 0

    /// Every connected window, weakly. Inventories include each window's document.
    var registeredWindows: [RegisteredWindowState] = []
    /// One physical root and lifetime scope, shared by its connected windows.
    var workspaceRoots: [WorkspaceFileSystemRootAuthority: WorkspaceRootReference] = [:]
    var activeImageInsertions: [UUID: (window: RegisteredWindowState, rootURL: URL)] = [:]
    var sessionPolicy = WorkspaceSessionLRUPolicy(limit: 8)
    /// A namespace mutation fences image placement across the workspace, including mutations
    /// whose selected item is not itself an open document (for example an asset directory).
    var workspaceMutationNamespaceDepth = 0

    var workspaceMutationRecoveries: [UUID: WorkspaceMutationRecoveryContext] = [:]
    // swiftlint:disable:next identifier_name
    var workspaceMutationOperationRecoveryRecords: [UUID: WorkspaceMutationOperationRecoveryRecord] = [:]
    // swiftlint:disable:next identifier_name
    var workspaceMutationOperationRecoveryIDsWithUnpromotedText: Set<UUID> = []
    var workspaceMutationTextRecoverySessions: [UUID: DocumentSession] = [:]
    // swiftlint:disable:next identifier_name
    var pendingWorkspaceMutationTextRecoveryRecords: [WorkspaceMutationTextRecoveryRecord] = []
    // swiftlint:disable:next identifier_name
    var pendingWorkspaceMutationOperationRecoveryRecords: [WorkspaceMutationOperationRecoveryRecord] = []
    var workspaceMutationRecoveryLoadErrors: [Error] = []
    // swiftlint:disable:next identifier_name
    var workspaceMutationOperationRecoveryLoadError: Error?
    var workspaceMutationTextRecoveryLoadError: Error?
    // swiftlint:disable:next identifier_name
    @Published var workspaceMutationOperationRecoveryLoadFailed = false
    @Published var workspaceMutationTextRecoveryLoadFailed = false

    /// Loads recents and each recovery store exactly once, in `AppState.init`'s order.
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
        self.workspaceMutationOperationRecoveryStore = workspaceMutationOperationRecoveryStore
        self.workspaceMutationTextRecoveryStore = workspaceMutationTextRecoveryStore
        self.reportedTrashBookmarkAccess = reportedTrashBookmarkAccess
        self.userDefaults = userDefaults
        self.shouldRestoreLastOpenedFile = shouldRestoreLastOpenedFile
        self.preferences = preferences
        recentItemURLs = (try? recentItemStore.restore()) ?? []
        do {
            pendingWorkspaceMutationOperationRecoveryRecords = try workspaceMutationOperationRecoveryStore.load()
        } catch {
            workspaceMutationOperationRecoveryLoadFailed = true
            workspaceMutationOperationRecoveryLoadError = error
            workspaceMutationRecoveryLoadErrors.append(error)
        }
        do {
            pendingWorkspaceMutationTextRecoveryRecords = try workspaceMutationTextRecoveryStore.load()
        } catch {
            workspaceMutationTextRecoveryLoadFailed = true
            workspaceMutationTextRecoveryLoadError = error
            workspaceMutationRecoveryLoadErrors.append(error)
        }
    }

    deinit {
        autosaveTask?.cancel()
        table.cancelAllTasksAndStopRetiredOwners()
    }

    func noteMenuEnablementDidChange() {
        menuEnablementDidChange.send()
    }
}

// MARK: - O(1) ManagedSessionTable Mutators with Invariant Notifications

@MainActor
extension AppDocumentRegistry {
    func setPendingExternalText(_ value: String?, for url: URL) {
        setFence(\.pendingExternalText, value, for: url)
    }

    func setPendingExternalFileVersion(_ value: ObservedRetainedFileVersion?, for url: URL) {
        setFence(\.pendingExternalFileVersion, value, for: url)
    }

    func setDeferredExternalResolution(_ value: DeferredExternalChangeResolution?, for url: URL) {
        setFence(\.deferredExternalResolution, value, for: url)
    }

    func setDetached(_ isDetached: Bool, for url: URL) {
        let wasDetached = table[url: url].isDetached
        table[url: url].isDetached = isDetached
        noteFenceDidChange(urls: wasDetached || isDetached ? [url] : [])
        if wasDetached, !isDetached {
            table.clearCleanDetachedRecords(forStateURL: url)
        }
    }

    func setExternalReloadTask(_ value: ExternalReloadTask?, for id: ObjectIdentifier) {
        setFence(\.externalReloadTask, value, for: id)
    }

    func setExternalDiskInspectionTask(_ value: ExternalDiskInspectionTask?, for id: ObjectIdentifier) {
        setFence(\.externalDiskInspectionTask, value, for: id)
    }

    func setPendingExternalReloadApplication(_ value: PendingExternalReloadApplication?, for id: ObjectIdentifier) {
        setFence(\.pendingExternalReloadApplication, value, for: id)
    }

    func setIndeterminateWrite(_ value: WorkspaceIndeterminateFileWrite?, for id: ObjectIdentifier) {
        setFence(\.indeterminateWrite, value, for: id)
        noteMenuEnablementDidChange()
    }

    func setMutationWriteFence(_ value: Bool, for id: ObjectIdentifier) {
        setFence(\.hasMutationWriteFence, value, for: id)
        noteMenuEnablementDidChange()
    }

    func setIndeterminateMutation(_ value: Bool, for id: ObjectIdentifier) {
        setFence(\.hasIndeterminateMutation, value, for: id)
        noteMenuEnablementDidChange()
    }

    func cancelExternalReloadTask(for id: ObjectIdentifier) {
        let task = table[session: id].externalReloadTask
        setFence(\.externalReloadTask, nil, for: id)
        task?.task.cancel()
    }

    func cancelExternalDiskInspectionTask(for id: ObjectIdentifier) {
        let task = table[session: id].externalDiskInspectionTask
        setFence(\.externalDiskInspectionTask, nil, for: id)
        task?.task.cancel()
    }

    func clearAllMutationWriteFences() {
        let fenced = table.sessions.filter(\.value.hasMutationWriteFence).map(\.key)
        for id in fenced {
            table[session: id].hasMutationWriteFence = false
        }
        noteFenceDidChange(sessions: fenced)
        noteMenuEnablementDidChange()
    }

    func pruneRetainedState(keepingURLs retainedURLs: Set<URL>, keepingSessions retainedIDs: Set<ObjectIdentifier>) {
        let releasedURLs = table.urls.filter { !retainedURLs.contains($0.key) }
        for (url, var record) in releasedURLs {
            let wasDetached = record.isDetached
            record.clearExternalState()
            table[url: url] = record
            if wasDetached { table.clearCleanDetachedRecords(forStateURL: url) }
        }
        let releasedSessions = table.sessions.filter { !retainedIDs.contains($0.key) }
        for (id, var record) in releasedSessions {
            record.anchoredFileBinding = nil
            record.unanchoredOwnershipProof = nil
            record.imageAssetAuthority = nil
            record.indeterminateWrite = nil
            record.indeterminateWriteContext = nil
            record.hasIndeterminateMutation = false
            table[session: id] = record
        }
        noteFenceDidChange(
            sessions: releasedSessions.filter(\.value.isWriteIndeterminate).map(\.key),
            urls: releasedURLs.filter(\.value.refusesReplace).map(\.key)
        )
        noteMenuEnablementDidChange()
    }

    func clearExactURLState(matching target: URL, matcher: (URL, URL) -> Bool) {
        let matches = table.urls.filter { matcher($0.key, target) }
        for (url, var record) in matches {
            let wasDetached = record.isDetached
            record.warmSession = nil
            record.retiredSession = nil
            record.clearExternalState()
            table[url: url] = record
            if wasDetached { table.clearCleanDetachedRecords(forStateURL: url) }
        }
        noteFenceDidChange(urls: matches.filter(\.value.refusesReplace).map(\.key))
    }

    func exactURLRecord(matching target: URL, matcher: (URL, URL) -> Bool) -> ManagedURLRecord? {
        if let exact = table.urls.first(where: { matcher($0.key, target) }) {
            return exact.value
        }
        return nil
    }

    func cancelTextRecoveryTask(for id: ObjectIdentifier) {
        let task = table[session: id].textRecoveryTask
        table[session: id].textRecoveryTask = nil
        task?.cancel()
    }
}
