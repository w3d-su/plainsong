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
    var onEditorReplaceAuthorityInputChange: @MainActor (StaticString, UInt) -> Void = { fileID, line in
        UnwiredContainerHook.report(
            "AppDocumentRegistry.onEditorReplaceAuthorityInputChange",
            fileID: fileID,
            line: line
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
    let workspaceMutationOperationRecoveryStore: any WorkspaceOperationRecoveryPersisting
    let workspaceMutationTextRecoveryStore: any WorkspaceMutationTextRecoveryPersisting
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

    /// Unified per-session & per-URL state (replaces 24 parallel dictionaries).
    var table = ManagedSessionTable()

    /// Editor installation & multi-window registry maps.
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
        table[url: url].pendingExternalText = value
        noteEditorReplaceAuthorityInputDidChange()
    }

    func setPendingExternalFileVersion(_ value: ObservedRetainedFileVersion?, for url: URL) {
        table[url: url].pendingExternalFileVersion = value
        noteEditorReplaceAuthorityInputDidChange()
    }

    func setDeferredExternalResolution(_ value: DeferredExternalChangeResolution?, for url: URL) {
        table[url: url].deferredExternalResolution = value
        noteEditorReplaceAuthorityInputDidChange()
    }

    func setDetached(_ isDetached: Bool, for url: URL) {
        let wasDetached = table[url: url].isDetached
        table[url: url].isDetached = isDetached
        noteEditorReplaceAuthorityInputDidChange()
        if wasDetached, !isDetached {
            table.clearCleanDetachedRecords(forStateURL: url)
        }
    }

    func setExternalReloadTask(_ value: ExternalReloadTask?, for id: ObjectIdentifier) {
        table[session: id].externalReloadTask = value
        noteEditorReplaceAuthorityInputDidChange()
    }

    func setExternalDiskInspectionTask(_ value: ExternalDiskInspectionTask?, for id: ObjectIdentifier) {
        table[session: id].externalDiskInspectionTask = value
        noteEditorReplaceAuthorityInputDidChange()
    }

    func setPendingExternalReloadApplication(_ value: PendingExternalReloadApplication?, for id: ObjectIdentifier) {
        table[session: id].pendingExternalReloadApplication = value
        noteEditorReplaceAuthorityInputDidChange()
    }

    func setIndeterminateWrite(_ value: WorkspaceIndeterminateFileWrite?, for id: ObjectIdentifier) {
        table[session: id].indeterminateWrite = value
        noteEditorReplaceAuthorityInputDidChange()
        noteMenuEnablementDidChange()
    }

    func setMutationWriteFence(_ value: Bool, for id: ObjectIdentifier) {
        table[session: id].hasMutationWriteFence = value
        noteEditorReplaceAuthorityInputDidChange()
        noteMenuEnablementDidChange()
    }

    func setIndeterminateMutation(_ value: Bool, for id: ObjectIdentifier) {
        table[session: id].hasIndeterminateMutation = value
        noteEditorReplaceAuthorityInputDidChange()
        noteMenuEnablementDidChange()
    }

    func cancelExternalReloadTask(for id: ObjectIdentifier) {
        let task = table[session: id].externalReloadTask
        table[session: id].externalReloadTask = nil
        noteEditorReplaceAuthorityInputDidChange()
        task?.task.cancel()
    }

    func cancelExternalDiskInspectionTask(for id: ObjectIdentifier) {
        let task = table[session: id].externalDiskInspectionTask
        table[session: id].externalDiskInspectionTask = nil
        noteEditorReplaceAuthorityInputDidChange()
        task?.task.cancel()
    }

    func clearAllMutationWriteFences() {
        for id in Array(table.sessions.keys) where table[session: id].hasMutationWriteFence {
            table[session: id].hasMutationWriteFence = false
        }
        noteEditorReplaceAuthorityInputDidChange()
        noteMenuEnablementDidChange()
    }

    func pruneRetainedState(keepingURLs retainedURLs: Set<URL>, keepingSessions retainedIDs: Set<ObjectIdentifier>) {
        for url in Array(table.urls.keys) where !retainedURLs.contains(url) {
            let wasDetached = table[url: url].isDetached
            var record = table[url: url]
            record.pendingExternalText = nil
            record.pendingExternalFileVersion = nil
            record.deferredExternalResolution = nil
            record.externalResolutionIntentCapture = nil
            record.lastKnownDiskHash = nil
            record.lastKnownDiskModificationDate = nil
            record.isDetached = false
            table[url: url] = record
            if wasDetached { table.clearCleanDetachedRecords(forStateURL: url) }
        }
        for id in Array(table.sessions.keys) where !retainedIDs.contains(id) {
            var record = table[session: id]
            record.anchoredFileBinding = nil
            record.unanchoredOwnershipProof = nil
            record.imageAssetAuthority = nil
            record.indeterminateWrite = nil
            record.indeterminateWriteContext = nil
            record.hasIndeterminateMutation = false
            table[session: id] = record
        }
        noteEditorReplaceAuthorityInputDidChange()
        noteMenuEnablementDidChange()
    }

    func clearExactURLState(matching target: URL, matcher: (URL, URL) -> Bool) {
        for url in Array(table.urls.keys) where matcher(url, target) {
            let wasDetached = table[url: url].isDetached
            var record = table[url: url]
            record.warmSession = nil
            record.retiredSession = nil
            record.lastKnownDiskHash = nil
            record.lastKnownDiskModificationDate = nil
            record.pendingExternalText = nil
            record.pendingExternalFileVersion = nil
            record.deferredExternalResolution = nil
            record.externalResolutionIntentCapture = nil
            record.isDetached = false
            table[url: url] = record
            if wasDetached { table.clearCleanDetachedRecords(forStateURL: url) }
        }
        noteEditorReplaceAuthorityInputDidChange()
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
