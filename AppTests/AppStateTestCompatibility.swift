import AppKit
import Combine
import EditorKit
import Foundation
import MarkdownCore
@testable import Plainsong
import WorkspaceKit

// Test-only compatibility layer preserving the pre-overhaul `AppState` forwarding properties and
// `AppDocumentRegistry` dictionary projections for `AppTests` without keeping O(N) projection
// boilerplate or façade forwarding in production `App/`.

extension ManagedSessionTable {
    func sessionMap<Value>(_ keyPath: KeyPath<ManagedSessionRecord, Value?>) -> [ObjectIdentifier: Value] {
        var result: [ObjectIdentifier: Value] = [:]
        result.reserveCapacity(sessions.count)
        for (id, record) in sessions {
            if let value = record[keyPath: keyPath] { result[id] = value }
        }
        return result
    }

    mutating func replaceSessionMap<Value>(
        _ keyPath: WritableKeyPath<ManagedSessionRecord, Value?>,
        with map: [ObjectIdentifier: Value]
    ) {
        let keys = Set(sessions.keys).union(map.keys)
        for id in keys {
            var record = self[session: id]
            record[keyPath: keyPath] = map[id]
            self[session: id] = record
        }
    }

    func sessionSet(_ keyPath: KeyPath<ManagedSessionRecord, Bool>) -> Set<ObjectIdentifier> {
        var result: Set<ObjectIdentifier> = []
        for (id, record) in sessions where record[keyPath: keyPath] {
            result.insert(id)
        }
        return result
    }

    mutating func replaceSessionSet(
        _ keyPath: WritableKeyPath<ManagedSessionRecord, Bool>,
        with set: Set<ObjectIdentifier>
    ) {
        let keys = Set(sessions.keys).union(set)
        for id in keys {
            var record = self[session: id]
            record[keyPath: keyPath] = set.contains(id)
            self[session: id] = record
        }
    }

    func urlMap<Value>(_ keyPath: KeyPath<ManagedURLRecord, Value?>) -> [URL: Value] {
        var result: [URL: Value] = [:]
        result.reserveCapacity(urls.count)
        for (url, record) in urls {
            if let value = record[keyPath: keyPath] { result[url] = value }
        }
        return result
    }

    mutating func replaceURLMap<Value>(
        _ keyPath: WritableKeyPath<ManagedURLRecord, Value?>,
        with map: [URL: Value]
    ) {
        let keys = Set(urls.keys).union(map.keys)
        for url in keys {
            var record = self[url: url]
            record[keyPath: keyPath] = map[url]
            self[url: url] = record
        }
    }

    func urlSet(_ keyPath: KeyPath<ManagedURLRecord, Bool>) -> Set<URL> {
        var result: Set<URL> = []
        for (url, record) in urls where record[keyPath: keyPath] {
            result.insert(url)
        }
        return result
    }

    mutating func replaceURLSet(
        _ keyPath: WritableKeyPath<ManagedURLRecord, Bool>,
        with set: Set<URL>
    ) {
        let keys = Set(urls.keys).union(set)
        for url in keys {
            var record = self[url: url]
            record[keyPath: keyPath] = set.contains(url)
            self[url: url] = record
        }
    }

    func sessionUInt64Map(_ keyPath: KeyPath<ManagedSessionRecord, UInt64>) -> [ObjectIdentifier: UInt64] {
        var result: [ObjectIdentifier: UInt64] = [:]
        for (id, record) in sessions where record[keyPath: keyPath] != 0 {
            result[id] = record[keyPath: keyPath]
        }
        return result
    }

    mutating func replaceSessionUInt64Map(
        _ keyPath: WritableKeyPath<ManagedSessionRecord, UInt64>,
        with map: [ObjectIdentifier: UInt64]
    ) {
        let keys = Set(sessions.keys).union(map.keys)
        for id in keys {
            var record = self[session: id]
            record[keyPath: keyPath] = map[id] ?? 0
            self[session: id] = record
        }
    }

    func retainedOwnersMap() -> [ObjectIdentifier: [RetiredWorkspaceAuthorityOwner]] {
        var result: [ObjectIdentifier: [RetiredWorkspaceAuthorityOwner]] = [:]
        for (id, record) in sessions where !record.retainedAuthorityOwners.isEmpty {
            result[id] = record.retainedAuthorityOwners
        }
        return result
    }

    mutating func replaceRetainedOwnersMap(_ map: [ObjectIdentifier: [RetiredWorkspaceAuthorityOwner]]) {
        let keys = Set(sessions.keys).union(map.keys)
        for id in keys {
            var record = self[session: id]
            record.retainedAuthorityOwners = map[id] ?? []
            self[session: id] = record
        }
    }
}

@MainActor
extension AppDocumentRegistry {
    var sessionCache: [URL: DocumentSession] {
        get { table.urlMap(\.warmSession) }
        set { table.replaceURLMap(\.warmSession, with: newValue) }
    }

    var retiredEditorDocumentSessions: [URL: RetiredEditorDocumentSession] {
        get { table.urlMap(\.retiredSession) }
        set { table.replaceURLMap(\.retiredSession, with: newValue) }
    }

    var lastKnownDiskHashes: [URL: String] {
        get { table.urlMap(\.lastKnownDiskHash) }
        set { table.replaceURLMap(\.lastKnownDiskHash, with: newValue) }
    }

    var lastKnownDiskModificationDates: [URL: Date] {
        get { table.urlMap(\.lastKnownDiskModificationDate) }
        set { table.replaceURLMap(\.lastKnownDiskModificationDate, with: newValue) }
    }

    var pendingExternalTexts: [URL: String] {
        get { table.urlMap(\.pendingExternalText) }
        set { table.replaceURLMap(\.pendingExternalText, with: newValue); noteEditorReplaceAuthorityInputDidChange() }
    }

    var pendingExternalFileVersions: [URL: ObservedRetainedFileVersion] {
        get { table.urlMap(\.pendingExternalFileVersion) }
        set {
            table.replaceURLMap(\.pendingExternalFileVersion, with: newValue)
            noteEditorReplaceAuthorityInputDidChange()
        }
    }

    var deferredExternalChangeResolutions: [URL: DeferredExternalChangeResolution] {
        get { table.urlMap(\.deferredExternalResolution) }
        set {
            table.replaceURLMap(\.deferredExternalResolution, with: newValue)
            noteEditorReplaceAuthorityInputDidChange()
        }
    }

    var externalResolutionIntentCaptures: [URL: ExternalResolutionIntentCapture] {
        get { table.urlMap(\.externalResolutionIntentCapture) }
        set { table.replaceURLMap(\.externalResolutionIntentCapture, with: newValue) }
    }

    var detachedSessionURLs: Set<URL> {
        get { table.urlSet(\.isDetached) }
        set {
            let oldValue = table.urlSet(\.isDetached)
            table.replaceURLSet(\.isDetached, with: newValue)
            noteEditorReplaceAuthorityInputDidChange()
            let reattached = oldValue.subtracting(newValue)
            for url in reattached {
                table.clearCleanDetachedRecords(forStateURL: url)
            }
        }
    }

    var editorDocumentBindingIDs: [ObjectIdentifier: EditorDocumentBindingID] {
        get { table.sessionMap(\.bindingID) }
        set { table.replaceSessionMap(\.bindingID, with: newValue) }
    }

    var editorWriterInstallations: [ObjectIdentifier: EditorDocumentBindingInstallation] {
        get { table.sessionMap(\.writerInstallation) }
        set { table.replaceSessionMap(\.writerInstallation, with: newValue) }
    }

    var sessionLifecycleGenerations: [ObjectIdentifier: UInt64] {
        get { table.sessionUInt64Map(\.lifecycleGeneration) }
        set { table.replaceSessionUInt64Map(\.lifecycleGeneration, with: newValue) }
    }

    var externalDiskEventGenerations: [ObjectIdentifier: UInt64] {
        get { table.sessionUInt64Map(\.externalDiskEventGeneration) }
        set { table.replaceSessionUInt64Map(\.externalDiskEventGeneration, with: newValue) }
    }

    var sessionAutosaveTasks: [ObjectIdentifier: SessionBackgroundTask] {
        get { table.sessionMap(\.autosaveTask) }
        set { table.replaceSessionMap(\.autosaveTask, with: newValue) }
    }

    var externalReloadTasks: [ObjectIdentifier: ExternalReloadTask] {
        get { table.sessionMap(\.externalReloadTask) }
        set { table.replaceSessionMap(\.externalReloadTask, with: newValue); noteEditorReplaceAuthorityInputDidChange()
        }
    }

    var externalDiskInspectionTasks: [ObjectIdentifier: ExternalDiskInspectionTask] {
        get { table.sessionMap(\.externalDiskInspectionTask) }
        set {
            table.replaceSessionMap(\.externalDiskInspectionTask, with: newValue)
            noteEditorReplaceAuthorityInputDidChange()
        }
    }

    var pendingExternalReloadApplications: [ObjectIdentifier: PendingExternalReloadApplication] {
        get { table.sessionMap(\.pendingExternalReloadApplication) }
        set {
            table.replaceSessionMap(\.pendingExternalReloadApplication, with: newValue)
            noteEditorReplaceAuthorityInputDidChange()
        }
    }

    var cleanDetachedSessionRecords: [ObjectIdentifier: CleanDetachedSessionRecord] {
        get { table.sessionMap(\.cleanDetachedRecord) }
        set { table.replaceSessionMap(\.cleanDetachedRecord, with: newValue) }
    }

    var anchoredSessionFileBindings: [ObjectIdentifier: AnchoredWorkspaceSessionFileBinding] {
        get { table.sessionMap(\.anchoredFileBinding) }
        set { table.replaceSessionMap(\.anchoredFileBinding, with: newValue) }
    }

    var unanchoredManagedSessionOwnershipProofs: [ObjectIdentifier: UnanchoredManagedSessionOwnershipProof] {
        get { table.sessionMap(\.unanchoredOwnershipProof) }
        set { table.replaceSessionMap(\.unanchoredOwnershipProof, with: newValue) }
    }

    var editorImageAssetDocumentAuthorities: [ObjectIdentifier: RetainedEditorImageAssetDocumentAuthority] {
        get { table.sessionMap(\.imageAssetAuthority) }
        set { table.replaceSessionMap(\.imageAssetAuthority, with: newValue) }
    }

    var indeterminateSessionWrites: [ObjectIdentifier: WorkspaceIndeterminateFileWrite] {
        get { table.sessionMap(\.indeterminateWrite) }
        set {
            table.replaceSessionMap(\.indeterminateWrite, with: newValue)
            noteEditorReplaceAuthorityInputDidChange()
            noteMenuEnablementDidChange()
        }
    }

    var indeterminateSessionWriteContexts: [ObjectIdentifier: IndeterminateSessionWriteContext] {
        get { table.sessionMap(\.indeterminateWriteContext) }
        set { table.replaceSessionMap(\.indeterminateWriteContext, with: newValue) }
    }

    var workspaceMutationWriteFences: Set<ObjectIdentifier> {
        get { table.sessionSet(\.hasMutationWriteFence) }
        set {
            table.replaceSessionSet(\.hasMutationWriteFence, with: newValue)
            noteEditorReplaceAuthorityInputDidChange()
            noteMenuEnablementDidChange()
        }
    }

    var saveAsPanelSessions: Set<ObjectIdentifier> {
        get { table.sessionSet(\.isSaveAsPanelOpen) }
        set { table.replaceSessionSet(\.isSaveAsPanelOpen, with: newValue) }
    }

    var indeterminateWorkspaceMutationSessions: Set<ObjectIdentifier> {
        get { table.sessionSet(\.hasIndeterminateMutation) }
        set {
            table.replaceSessionSet(\.hasIndeterminateMutation, with: newValue)
            noteEditorReplaceAuthorityInputDidChange()
            noteMenuEnablementDidChange()
        }
    }

    var workspaceMutationRecoveryIDBySession: [ObjectIdentifier: UUID] {
        get { table.sessionMap(\.mutationRecoveryID) }
        set { table.replaceSessionMap(\.mutationRecoveryID, with: newValue) }
    }

    var workspaceMutationTextRecoveryContexts: [ObjectIdentifier: WorkspaceMutationTextRecoveryContext] {
        get { table.sessionMap(\.textRecoveryContext) }
        set { table.replaceSessionMap(\.textRecoveryContext, with: newValue) }
    }

    var workspaceMutationTextRecoveryTasks: [ObjectIdentifier: Task<Void, Never>] {
        get { table.sessionMap(\.textRecoveryTask) }
        set { table.replaceSessionMap(\.textRecoveryTask, with: newValue) }
    }

    var retainedWorkspaceAuthorityOwners: [ObjectIdentifier: [RetiredWorkspaceAuthorityOwner]] {
        get { table.retainedOwnersMap() }
        set { table.replaceRetainedOwnersMap(newValue) }
    }
}

@MainActor
extension AppState {
    // MARK: Registry forwarding

    var isSaving: Bool {
        get { registry.isSaving }
        _modify { yield &registry.isSaving }
    }

    var recentItemURLs: [URL] {
        get { registry.recentItemURLs }
        _modify { yield &registry.recentItemURLs }
    }

    var workspaceMutationReconciliationPrompt: WorkspaceMutationReconciliationPrompt? {
        get { registry.workspaceMutationReconciliationPrompt }
        _modify { yield &registry.workspaceMutationReconciliationPrompt }
    }

    var fileWriteArtifactNotices: [FileWriteArtifactNotice] {
        get { registry.fileWriteArtifactNotices }
        _modify { yield &registry.fileWriteArtifactNotices }
    }

    var workspaceTrashCleanupNotices: [WorkspaceTrashCleanupNotice] {
        get { registry.workspaceTrashCleanupNotices }
        _modify { yield &registry.workspaceTrashCleanupNotices }
    }

    var fileStore: MarkdownFileStore {
        registry.fileStore
    }

    var coherentFileReader: any WorkspaceCoherentFileReading {
        registry.coherentFileReader
    }

    var externalReloadApplicationPreparer: any ExternalReloadApplicationPreparing {
        registry.externalReloadApplicationPreparer
    }

    var lastOpenedFileStore: any LastOpenedFilePersisting {
        registry.lastOpenedFileStore
    }

    var recentItemStore: any RecentItemPersisting {
        registry.recentItemStore
    }

    var directoryScanner: any WorkspaceDirectoryScanning {
        registry.directoryScanner
    }

    var workspaceSearchStreamProvider: any WorkspaceSearchStreamProviding {
        registry.workspaceSearchStreamProvider
    }

    var workspaceSearchLimits: WorkspaceSearchLimits {
        registry.workspaceSearchLimits
    }

    var workspaceSearchDebounceNanoseconds: UInt64 {
        registry.workspaceSearchDebounceNanoseconds
    }

    var fileOperations: WorkspaceFileOperations {
        registry.fileOperations
    }

    var workspaceMutationOperationRecoveryStore: any WorkspaceOperationRecoveryPersisting {
        registry.workspaceMutationOperationRecoveryStore
    }

    var workspaceMutationTextRecoveryStore: any WorkspaceMutationTextRecoveryPersisting {
        registry.workspaceMutationTextRecoveryStore
    }

    var reportedTrashBookmarkAccess: any ReportedTrashBookmarkAccessing {
        registry.reportedTrashBookmarkAccess
    }

    var userDefaults: UserDefaults {
        registry.userDefaults
    }

    var editorImageThumbnailAdapter: WorkspaceEditorImageThumbnailAdapter {
        registry.editorImageThumbnailAdapter
    }

    var shouldRestoreLastOpenedFile: Bool {
        registry.shouldRestoreLastOpenedFile
    }

    var autosaveTask: Task<Void, Never>? {
        get { registry.autosaveTask }
        _modify { yield &registry.autosaveTask }
    }

    var anchoredFileSaveOverride: (@MainActor (
        String, WorkspaceFileSystemLocation, WorkspaceNoFollowFileWriteExpectation
    ) throws -> WorkspaceFileWriteOutcome)? {
        get { registry.anchoredFileSaveOverride }
        _modify { yield &registry.anchoredFileSaveOverride }
    }

    var didAttemptRestore: Bool {
        get { registry.didAttemptRestore }
        _modify { yield &registry.didAttemptRestore }
    }

    var workspaceMutationRecoveries: [UUID: WorkspaceMutationRecoveryContext] {
        get { registry.workspaceMutationRecoveries }
        _modify { yield &registry.workspaceMutationRecoveries }
    }

    var workspaceMutationOperationRecoveryRecords: [UUID: WorkspaceMutationOperationRecoveryRecord] {
        get { registry.workspaceMutationOperationRecoveryRecords }
        _modify { yield &registry.workspaceMutationOperationRecoveryRecords }
    }

    var workspaceMutationOperationRecoveryIDsWithUnpromotedText: Set<UUID> {
        get { registry.workspaceMutationOperationRecoveryIDsWithUnpromotedText }
        _modify { yield &registry.workspaceMutationOperationRecoveryIDsWithUnpromotedText }
    }

    var workspaceMutationTextRecoverySessions: [UUID: DocumentSession] {
        get { registry.workspaceMutationTextRecoverySessions }
        _modify { yield &registry.workspaceMutationTextRecoverySessions }
    }

    var pendingWorkspaceMutationTextRecoveryRecords: [WorkspaceMutationTextRecoveryRecord] {
        get { registry.pendingWorkspaceMutationTextRecoveryRecords }
        _modify { yield &registry.pendingWorkspaceMutationTextRecoveryRecords }
    }

    var pendingWorkspaceMutationOperationRecoveryRecords: [WorkspaceMutationOperationRecoveryRecord] {
        get { registry.pendingWorkspaceMutationOperationRecoveryRecords }
        _modify { yield &registry.pendingWorkspaceMutationOperationRecoveryRecords }
    }

    var workspaceMutationRecoveryLoadErrors: [Error] {
        get { registry.workspaceMutationRecoveryLoadErrors }
        _modify { yield &registry.workspaceMutationRecoveryLoadErrors }
    }

    var workspaceMutationOperationRecoveryLoadError: Error? {
        get { registry.workspaceMutationOperationRecoveryLoadError }
        _modify { yield &registry.workspaceMutationOperationRecoveryLoadError }
    }

    var workspaceMutationTextRecoveryLoadError: Error? {
        get { registry.workspaceMutationTextRecoveryLoadError }
        _modify { yield &registry.workspaceMutationTextRecoveryLoadError }
    }

    var workspaceMutationOperationRecoveryLoadFailed: Bool {
        get { registry.workspaceMutationOperationRecoveryLoadFailed }
        _modify { yield &registry.workspaceMutationOperationRecoveryLoadFailed }
    }

    var workspaceMutationTextRecoveryLoadFailed: Bool {
        get { registry.workspaceMutationTextRecoveryLoadFailed }
        _modify { yield &registry.workspaceMutationTextRecoveryLoadFailed }
    }

    // MARK: Session registry forwarding

    var sessionAutosaveTasks: [ObjectIdentifier: SessionBackgroundTask] {
        get { registry.sessionAutosaveTasks }
        set { registry.sessionAutosaveTasks = newValue }
    }

    var workspaceMutationRecoveryIDBySession: [ObjectIdentifier: UUID] {
        get { registry.workspaceMutationRecoveryIDBySession }
        set { registry.workspaceMutationRecoveryIDBySession = newValue }
    }

    var workspaceMutationTextRecoveryContexts: [ObjectIdentifier: WorkspaceMutationTextRecoveryContext] {
        get { registry.workspaceMutationTextRecoveryContexts }
        set { registry.workspaceMutationTextRecoveryContexts = newValue }
    }

    var workspaceMutationTextRecoveryTasks: [ObjectIdentifier: Task<Void, Never>] {
        get { registry.workspaceMutationTextRecoveryTasks }
        set { registry.workspaceMutationTextRecoveryTasks = newValue }
    }

    var editorDocumentBindingIDs: [ObjectIdentifier: EditorDocumentBindingID] {
        get { registry.editorDocumentBindingIDs }
        set { registry.editorDocumentBindingIDs = newValue }
    }

    var editorDocumentBindingSessions: [EditorDocumentBindingID: DocumentSession] {
        get { registry.editorDocumentBindingSessions }
        _modify { yield &registry.editorDocumentBindingSessions }
    }

    var editorBindingInstallations: [EditorDocumentBindingInstallation: DocumentSession] {
        get { registry.editorBindingInstallations }
        _modify { yield &registry.editorBindingInstallations }
    }

    var editorWriterInstallations: [ObjectIdentifier: EditorDocumentBindingInstallation] {
        get { registry.editorWriterInstallations }
        set { registry.editorWriterInstallations = newValue }
    }

    var pendingEditorSourceInstallations: [EditorDocumentBindingInstallation: DocumentSession] {
        get { registry.pendingEditorSourceInstallations }
        _modify { yield &registry.pendingEditorSourceInstallations }
    }

    var editorDocumentSourceFullComparisonCounts: [EditorDocumentSourceFullComparisonKind: Int] {
        get { registry.editorDocumentSourceFullComparisonCounts }
        _modify { yield &registry.editorDocumentSourceFullComparisonCounts }
    }

    var editorDocumentSourceSynchronizers: [EditorDocumentBindingInstallation: EditorDocumentSourceSynchronizer] {
        get { registry.editorDocumentSourceSynchronizers }
        _modify { yield &registry.editorDocumentSourceSynchronizers }
    }

    var deferredExternalChangeResolutions: [URL: DeferredExternalChangeResolution] {
        get { registry.deferredExternalChangeResolutions }
        set { registry.deferredExternalChangeResolutions = newValue }
    }

    var externalResolutionIntentCaptures: [URL: ExternalResolutionIntentCapture] {
        get { registry.externalResolutionIntentCaptures }
        set { registry.externalResolutionIntentCaptures = newValue }
    }

    var externalReloadTasks: [ObjectIdentifier: ExternalReloadTask] {
        get { registry.externalReloadTasks }
        set { registry.externalReloadTasks = newValue }
    }

    var externalDiskInspectionTasks: [ObjectIdentifier: ExternalDiskInspectionTask] {
        get { registry.externalDiskInspectionTasks }
        set { registry.externalDiskInspectionTasks = newValue }
    }

    var pendingExternalReloadApplications: [ObjectIdentifier: PendingExternalReloadApplication] {
        get { registry.pendingExternalReloadApplications }
        set { registry.pendingExternalReloadApplications = newValue }
    }

    var nextExternalReloadGeneration: UInt64 {
        get { registry.nextExternalReloadGeneration }
        _modify { yield &registry.nextExternalReloadGeneration }
    }

    var externalDiskEventGenerations: [ObjectIdentifier: UInt64] {
        get { registry.externalDiskEventGenerations }
        set { registry.externalDiskEventGenerations = newValue }
    }

    var retiredEditorDocumentSessions: [URL: RetiredEditorDocumentSession] {
        get { registry.retiredEditorDocumentSessions }
        set { registry.retiredEditorDocumentSessions = newValue }
    }

    var sessionLifecycleGenerations: [ObjectIdentifier: UInt64] {
        get { registry.sessionLifecycleGenerations }
        set { registry.sessionLifecycleGenerations = newValue }
    }

    var sessionPolicy: WorkspaceSessionLRUPolicy {
        get { registry.sessionPolicy }
        _modify { yield &registry.sessionPolicy }
    }

    var lastKnownDiskHashes: [URL: String] {
        get { registry.lastKnownDiskHashes }
        set { registry.lastKnownDiskHashes = newValue }
    }

    var lastKnownDiskModificationDates: [URL: Date] {
        get { registry.lastKnownDiskModificationDates }
        set { registry.lastKnownDiskModificationDates = newValue }
    }

    var pendingExternalTexts: [URL: String] {
        get { registry.pendingExternalTexts }
        set { registry.pendingExternalTexts = newValue }
    }

    var pendingExternalFileVersions: [URL: ObservedRetainedFileVersion] {
        get { registry.pendingExternalFileVersions }
        set { registry.pendingExternalFileVersions = newValue }
    }

    var detachedSessionURLs: Set<URL> {
        get { registry.detachedSessionURLs }
        set { registry.detachedSessionURLs = newValue }
    }

    var cleanDetachedSessionRecords: [ObjectIdentifier: CleanDetachedSessionRecord] {
        get { registry.cleanDetachedSessionRecords }
        set { registry.cleanDetachedSessionRecords = newValue }
    }

    var anchoredSessionFileBindings: [ObjectIdentifier: AnchoredWorkspaceSessionFileBinding] {
        get { registry.anchoredSessionFileBindings }
        set { registry.anchoredSessionFileBindings = newValue }
    }

    var unanchoredManagedSessionOwnershipProofs: [ObjectIdentifier: UnanchoredManagedSessionOwnershipProof] {
        get { registry.unanchoredManagedSessionOwnershipProofs }
        set { registry.unanchoredManagedSessionOwnershipProofs = newValue }
    }

    var editorImageAssetDocumentAuthorities: [ObjectIdentifier: RetainedEditorImageAssetDocumentAuthority] {
        get { registry.editorImageAssetDocumentAuthorities }
        set { registry.editorImageAssetDocumentAuthorities = newValue }
    }

    var indeterminateSessionWrites: [ObjectIdentifier: WorkspaceIndeterminateFileWrite] {
        get { registry.indeterminateSessionWrites }
        set { registry.indeterminateSessionWrites = newValue }
    }

    var indeterminateSessionWriteContexts: [ObjectIdentifier: IndeterminateSessionWriteContext] {
        get { registry.indeterminateSessionWriteContexts }
        set { registry.indeterminateSessionWriteContexts = newValue }
    }

    var workspaceMutationWriteFences: Set<ObjectIdentifier> {
        get { registry.workspaceMutationWriteFences }
        set { registry.workspaceMutationWriteFences = newValue }
    }

    var workspaceMutationNamespaceDepth: Int {
        get { registry.workspaceMutationNamespaceDepth }
        _modify { yield &registry.workspaceMutationNamespaceDepth }
    }

    var indeterminateWorkspaceMutationSessions: Set<ObjectIdentifier> {
        get { registry.indeterminateWorkspaceMutationSessions }
        set { registry.indeterminateWorkspaceMutationSessions = newValue }
    }

    // MARK: WindowState forwarding

    var workspaceTreeRevealRequest: UInt64 {
        get { windowState.workspaceTreeRevealRequest }
        _modify { yield &windowState.workspaceTreeRevealRequest }
    }

    var workspaceSearchState: WorkspaceSearchState {
        get { windowState.workspaceSearchState }
        _modify { yield &windowState.workspaceSearchState }
    }

    var workspaceSearchUI: WorkspaceSearchUIState {
        get { windowState.workspaceSearchUI }
        _modify { yield &windowState.workspaceSearchUI }
    }

    var workspaceSearchFocusKeyEpoch: UInt64 {
        get { windowState.workspaceSearchFocusKeyEpoch }
        _modify { yield &windowState.workspaceSearchFocusKeyEpoch }
    }

    var workspaceSearchFocusKeyWindowCheck: ((NSWindow) -> Bool)? {
        get { windowState.workspaceSearchFocusKeyWindowCheck }
        _modify { yield &windowState.workspaceSearchFocusKeyWindowCheck }
    }

    var workspaceSidebarHiddenWindows: NSHashTable<NSWindow> {
        windowState.workspaceSidebarHiddenWindows
    }

    var editorNavigationCommand: EditorNavigationCommand? {
        get { windowState.editorNavigationCommand }
        _modify { yield &windowState.editorNavigationCommand }
    }

    var showAllFiles: Bool {
        get { windowState.showAllFiles }
        _modify { yield &windowState.showAllFiles }
    }

    var completionWorkspace: CompletionWorkspace {
        get { windowState.completionWorkspace }
        _modify { yield &windowState.completionWorkspace }
    }

    var presentedError: UserVisibleError? {
        get { windowState.presentedError }
        _modify { yield &windowState.presentedError }
    }

    var exportHTMLStatus: ExportHTMLStatus? {
        get { windowState.exportHTMLStatus }
        _modify { yield &windowState.exportHTMLStatus }
    }

    var externalChangePrompt: ExternalChangePrompt? {
        get { windowState.externalChangePrompt }
        _modify { yield &windowState.externalChangePrompt }
    }

    var missingFilePrompt: MissingFilePrompt? {
        get { windowState.missingFilePrompt }
        _modify { yield &windowState.missingFilePrompt }
    }

    var indeterminateFileWriteReconciliationPrompt: IndeterminateFileWriteReconciliationPrompt? {
        get { windowState.indeterminateFileWriteReconciliationPrompt }
        _modify { yield &windowState.indeterminateFileWriteReconciliationPrompt }
    }

    var workspaceSearchPostActivationHook: (@MainActor () throws -> Void)? {
        get { windowState.workspaceSearchPostActivationHook }
        _modify { yield &windowState.workspaceSearchPostActivationHook }
    }

    var workspaceSearchTask: Task<Void, Never>? {
        get { windowState.workspaceSearchTask }
        _modify { yield &windowState.workspaceSearchTask }
    }

    var workspaceSearchEditRefresh: WorkspaceSearchEditRefresh {
        get { windowState.workspaceSearchEditRefresh }
        _modify { yield &windowState.workspaceSearchEditRefresh }
    }

    var workspaceSearchTaskToken: UUID? {
        get { windowState.workspaceSearchTaskToken }
        _modify { yield &windowState.workspaceSearchTaskToken }
    }

    var workspaceSearchQueryGeneration: UInt64 {
        get { windowState.workspaceSearchQueryGeneration }
        _modify { yield &windowState.workspaceSearchQueryGeneration }
    }

    var workspaceSearchRefreshIntent: WorkspaceSearchRefreshIntent? {
        get { windowState.workspaceSearchRefreshIntent }
        _modify { yield &windowState.workspaceSearchRefreshIntent }
    }

    var editorNavigationChannel: EditorNavigationChannelState {
        windowState.editorNavigationChannel
    }

    var completionWorkspaceTask: Task<Void, Never>? {
        get { windowState.completionWorkspaceTask }
        _modify { yield &windowState.completionWorkspaceTask }
    }

    var completionWorkspaceBaseCache: CompletionWorkspaceBaseCache? {
        get { windowState.completionWorkspaceBaseCache }
        _modify { yield &windowState.completionWorkspaceBaseCache }
    }

    var documentChangeCancellable: AnyCancellable? {
        get { windowState.documentChangeCancellable }
        _modify { yield &windowState.documentChangeCancellable }
    }

    var exportHTMLOperations: ExportHTMLOperationRegistry {
        get { windowState.exportHTMLOperations }
        _modify { yield &windowState.exportHTMLOperations }
    }

    // MARK: WorkspaceRootContext forwarding

    var workspaceSnapshot: WorkspaceFileSnapshot? {
        get { workspaceRootContext.workspaceSnapshot }
        _modify { yield &workspaceRootContext.workspaceSnapshot }
    }

    var workspaceSearchRootAuthority: WorkspaceFileSystemRootAuthority? {
        get { workspaceRootContext.workspaceSearchRootAuthority }
        _modify { yield &workspaceRootContext.workspaceSearchRootAuthority }
    }

    var workspaceInstalledCaptureGeneration: UInt64? {
        get { workspaceRootContext.workspaceInstalledCaptureGeneration }
        _modify { yield &workspaceRootContext.workspaceInstalledCaptureGeneration }
    }

    var workspaceGeneration: UInt64 {
        get { workspaceRootContext.workspaceGeneration }
        _modify { yield &workspaceRootContext.workspaceGeneration }
    }

    var workspaceReloadTask: Task<Void, Never>? {
        get { workspaceRootContext.workspaceReloadTask }
        _modify { yield &workspaceRootContext.workspaceReloadTask }
    }

    var workspaceReloadPostProofHook: (@MainActor () throws -> Void)? {
        get { workspaceRootContext.workspaceReloadPostProofHook }
        _modify { yield &workspaceRootContext.workspaceReloadPostProofHook }
    }

    var workspaceReloadPostLoadHook: (@MainActor () throws -> Void)? {
        get { workspaceRootContext.workspaceReloadPostLoadHook }
        _modify { yield &workspaceRootContext.workspaceReloadPostLoadHook }
    }

    var workspaceReloadPostPrepareHook: (@MainActor () throws -> Void)? {
        get { workspaceRootContext.workspaceReloadPostPrepareHook }
        _modify { yield &workspaceRootContext.workspaceReloadPostPrepareHook }
    }

    var workspaceAccess: SecurityScopedResourceAccess? {
        get { workspaceRootContext.workspaceAccess }
        _modify { yield &workspaceRootContext.workspaceAccess }
    }

    var workspaceWatcher: WorkspaceEventWatcher? {
        get { workspaceRootContext.workspaceWatcher }
        _modify { yield &workspaceRootContext.workspaceWatcher }
    }

    var workspaceMutationRefreshPending: Bool {
        get { workspaceRootContext.workspaceMutationRefreshPending }
        _modify { yield &workspaceRootContext.workspaceMutationRefreshPending }
    }

    var workspaceMutationExternalRefreshPending: Bool {
        get { workspaceRootContext.workspaceMutationExternalRefreshPending }
        _modify { yield &workspaceRootContext.workspaceMutationExternalRefreshPending }
    }

    var workspaceMutationRefreshRootAuthority: WorkspaceFileSystemRootAuthority? {
        get { workspaceRootContext.workspaceMutationRefreshRootAuthority }
        _modify { yield &workspaceRootContext.workspaceMutationRefreshRootAuthority }
    }

    var workspaceImageAssetInsertionCount: Int {
        get { workspaceRootContext.workspaceImageAssetInsertionCount }
        _modify { yield &workspaceRootContext.workspaceImageAssetInsertionCount }
    }

    var editorImageAssetDiscardEventHandler: EditorImageAssetDiscardEventHandler? {
        get { workspaceRootContext.editorImageAssetDiscardEventHandler }
        _modify { yield &workspaceRootContext.editorImageAssetDiscardEventHandler }
    }

    var editorImageThumbnailRefreshProxy: EditorImageThumbnailRefreshProxy {
        workspaceRootContext.editorImageThumbnailRefreshProxy
    }

    func installWorkspaceMutationTextRecovery(
        for records: [WorkspaceTrashSessionRecord],
        reason: WorkspaceMutationTextRecoveryRecord.Reason
    ) {
        installWorkspaceMutationTextRecovery(for: records.map { ($0.session, $0.oldURL) }, reason: reason)
    }

    func installWorkspaceMutationTextRecovery(
        for records: [WorkspaceSessionRelocationRecord],
        reason: WorkspaceMutationTextRecoveryRecord.Reason
    ) {
        installWorkspaceMutationTextRecovery(for: records.map { ($0.session, $0.oldURL) }, reason: reason)
    }

    func workspaceMutationOperationRecoveryPayload(
        for recovery: WorkspaceMutationRecoveryContext
    ) -> WorkspaceMutationOperationRecoveryRecord.Payload {
        recovery.recordPayload
    }

    func markWorkspaceMutationRecoveryBundledTextCommitted(id: UUID) {
        registry.workspaceMutationOperationRecoveryIDsWithUnpromotedText.remove(id)
    }
}

extension AppState.RestoredRecoveryAuthorities {
    init(
        creationDestinationParentLocation: WorkspaceFileSystemLocation? = nil,
        creationCreatedItemLocation: WorkspaceFileSystemLocation? = nil,
        sourceParentLocation: WorkspaceFileSystemLocation? = nil,
        destinationParentLocation: WorkspaceFileSystemLocation? = nil,
        relocatedItemLocation: WorkspaceFileSystemLocation? = nil,
        trashExpectedItemLocation: WorkspaceFileSystemLocation? = nil,
        trashSourceParentLocation: WorkspaceFileSystemLocation? = nil,
        reportedTrashLocation: WorkspaceFileSystemLocation? = nil,
        reportedTrashDisplayURL: URL? = nil
    ) {
        self.init()
        self[.creationDestParent] = creationDestinationParentLocation
        self[.creationItem] = creationCreatedItemLocation
        self[.relocSrcParent] = sourceParentLocation
        self[.relocDstParent] = destinationParentLocation
        self[.relocItem] = relocatedItemLocation
        self[.trashItem] = trashExpectedItemLocation
        self[.trashSrcParent] = trashSourceParentLocation
        self[.reportedTrash] = reportedTrashLocation
        self.reportedTrashDisplayURL = reportedTrashDisplayURL
    }
}

extension WorkspaceCreationRecoveryContext {
    var destinationParentBookmarkData: Data? {
        data.destinationParentBookmarkData
    }

    var destinationParentDisplayURL: URL? {
        data.destinationParentDisplayURL
    }

    var destinationLeafName: String? {
        data.destinationLeafName
    }

    var destinationParentAuthorityLocation: WorkspaceFileSystemLocation? {
        locations[.creationDestParent]
    }

    var createdItemBookmarkData: Data? {
        data.createdItemBookmarkData
    }

    var createdItemDisplayURL: URL? {
        data.createdItemDisplayURL
    }

    var createdItemAuthorityLocation: WorkspaceFileSystemLocation? {
        locations[.creationItem]
    }

    var destinationParentAuthorityIsUnresolved: Bool {
        data.destinationParentBookmarkData != nil && locations[.creationDestParent] == nil
    }

    var createdItemAuthorityIsUnresolved: Bool {
        data.createdItemBookmarkData != nil && locations[.creationItem] == nil
    }

    var isPlanned: Bool {
        data.isPlanned ?? false
    }

    var expectedCreatedItem: WorkspaceItemMutationExpectation? {
        data.expectedCreatedItem?.runtimeValue
    }

    var recoveryExpectation: WorkspaceItemMutationExpectation? {
        data.recoveryExpectation?.runtimeValue
    }

    var actualPublishedExpectation: WorkspaceItemMutationExpectation? {
        data.actualPublishedExpectation?.runtimeValue
    }

    var reason: WorkspaceItemMutationFailure {
        get { data.reason }
        set { data.reason = newValue }
    }
}

extension WorkspaceRelocationRecoveryContext {
    var expectation: WorkspaceItemMutationExpectation {
        data.expectation.runtimeValue
    }

    var sourceParentAuthorityExpectation: WorkspaceItemMutationExpectation {
        data.sourceLocatorParentExpectation.runtimeValue
    }

    var destinationParentAuthorityExpectation: WorkspaceItemMutationExpectation {
        data.destinationLocatorParentExpectation.runtimeValue
    }

    var sourceParentBookmarkData: Data? {
        data.sourceParentBookmarkData
    }

    var sourceParentDisplayURL: URL? {
        data.sourceParentDisplayURL
    }

    var sourceLeafName: String? {
        data.sourceLeafName
    }

    var sourceParentAuthorityLocation: WorkspaceFileSystemLocation? {
        locations[.relocSrcParent]
    }

    var destinationParentBookmarkData: Data? {
        data.destinationParentBookmarkData
    }

    var destinationParentDisplayURL: URL? {
        data.destinationParentDisplayURL
    }

    var destinationLeafName: String? {
        data.destinationLeafName
    }

    var destinationParentAuthorityLocation: WorkspaceFileSystemLocation? {
        locations[.relocDstParent]
    }

    var relocatedItemBookmarkData: Data? {
        data.relocatedItemBookmarkData
    }

    var relocatedItemDisplayURL: URL? {
        data.relocatedItemDisplayURL
    }

    var relocatedItemAuthorityLocation: WorkspaceFileSystemLocation? {
        locations[.relocItem]
    }

    var reason: WorkspaceItemMutationFailure {
        get { data.reason }
        set { data.reason = newValue }
    }

    var actualMovedExpectation: WorkspaceItemMutationExpectation? {
        data.actualMovedExpectation?.runtimeValue
    }

    init(
        id: UUID, source: WorkspaceFileSystemLocation, destination: WorkspaceFileSystemLocation,
        expectation: WorkspaceItemMutationExpectation,
        sourceParentExpectation: WorkspaceItemMutationExpectation,
        destinationParentExpectation: WorkspaceItemMutationExpectation,
        sourceParentBookmarkData: Data? = nil, sourceParentDisplayURL: URL? = nil, sourceLeafName: String? = nil,
        sourceParentAuthorityExpectation: WorkspaceItemMutationExpectation? = nil,
        sourceParentAuthorityLocation: WorkspaceFileSystemLocation? = nil,
        destinationParentBookmarkData: Data? = nil, destinationParentDisplayURL: URL? = nil,
        destinationLeafName: String? = nil,
        destinationParentAuthorityExpectation: WorkspaceItemMutationExpectation? = nil,
        destinationParentAuthorityLocation: WorkspaceFileSystemLocation? = nil,
        relocatedItemBookmarkData: Data? = nil, relocatedItemDisplayURL: URL? = nil,
        relocatedItemAuthorityLocation: WorkspaceFileSystemLocation? = nil,
        sessionCommitState: WorkspaceMutationSessionCommitState = .unknown,
        reason: WorkspaceItemMutationFailure, actualMovedExpectation: WorkspaceItemMutationExpectation?,
        records: [AppState.WorkspaceSessionRelocationRecord], remainingSessionIDs: Set<ObjectIdentifier>
    ) {
        var locs: [AppState.RecoveryLocatorSlot: WorkspaceFileSystemLocation] = [:]
        locs[.relocSrcParent] = sourceParentAuthorityLocation
        locs[.relocDstParent] = destinationParentAuthorityLocation
        locs[.relocItem] = relocatedItemAuthorityLocation
        self.init(
            id: id, source: source, destination: destination,
            data: .init(
                sourceRelativePath: source.relativePath, destinationRelativePath: destination.relativePath,
                expectation: .init(expectation),
                sourceParentExpectation: .init(sourceParentExpectation),
                destinationParentExpectation: .init(destinationParentExpectation),
                sourceParentBookmarkData: sourceParentBookmarkData,
                sourceParentDisplayURL: sourceParentDisplayURL, sourceLeafName: sourceLeafName,
                sourceParentAuthorityExpectation: .init(sourceParentAuthorityExpectation ?? sourceParentExpectation),
                destinationParentBookmarkData: destinationParentBookmarkData,
                destinationParentDisplayURL: destinationParentDisplayURL, destinationLeafName: destinationLeafName,
                destinationParentAuthorityExpectation: .init(
                    destinationParentAuthorityExpectation ?? destinationParentExpectation
                ),
                relocatedItemBookmarkData: relocatedItemBookmarkData,
                relocatedItemDisplayURL: relocatedItemDisplayURL,
                sessionCommitPhase: sessionCommitState.recordPhase, reason: reason,
                actualMovedExpectation: actualMovedExpectation?.recordExpectation
            ),
            locations: locs, records: records, remainingSessionIDs: remainingSessionIDs
        )
    }
}

extension WorkspaceTrashRecoveryContext {
    var expectation: WorkspaceItemMutationExpectation {
        data.expectation.runtimeValue
    }

    var sourceParentAuthorityExpectation: WorkspaceItemMutationExpectation {
        data.sourceLocatorParentExpectation.runtimeValue
    }

    var sourceParentBookmarkData: Data? {
        data.sourceParentBookmarkData
    }

    var sourceParentDisplayURL: URL? {
        data.sourceParentDisplayURL
    }

    var sourceLeafName: String? {
        data.sourceLeafName
    }

    var sourceParentAuthorityLocation: WorkspaceFileSystemLocation? {
        locations[.trashSrcParent]
    }

    var expectedItemBookmarkData: Data? {
        data.expectedItemBookmarkData
    }

    var expectedItemDisplayURL: URL? {
        data.expectedItemDisplayURL
    }

    var expectedItemAuthorityLocation: WorkspaceFileSystemLocation? {
        locations[.trashItem]
    }

    var reportedTrashURL: URL? {
        data.reportedTrashURL
    }

    var reportedTrashBookmarkData: Data? {
        data.reportedTrashBookmarkData
    }

    var reportedTrashAuthorityLocation: WorkspaceFileSystemLocation? {
        locations[.reportedTrash]
    }

    var expectedItemAuthorityIsUnresolved: Bool {
        data.expectedItemBookmarkData != nil && locations[.trashItem] == nil
    }

    var reason: WorkspaceItemMutationFailure {
        get { data.reason }
        set { data.reason = newValue }
    }

    var cleanupState: WorkspaceTrashStagingCleanupState {
        get {
            switch data.cleanupState {
            case .notCreated: .notCreated
            case let .removalIndeterminate(path):
                (try? source.rootAuthority.location(relativePath: path))
                    .map { .removalIndeterminate($0) } ?? .notCreated
            case .removed: .removed
            }
        }
        set {
            switch newValue {
            case .notCreated: data.cleanupState = .notCreated
            case let .removalIndeterminate(loc): data
                .cleanupState = .removalIndeterminate(relativePath: loc.relativePath)
            case .removed: data.cleanupState = .removed
            }
        }
    }

    var actualStagedExpectation: WorkspaceItemMutationExpectation? {
        data.actualStagedExpectation?.runtimeValue
    }

    var actualStagedEntryRecoveryLocation: WorkspaceFileSystemLocation? {
        actualStagedEntryLocation
    }

    init(
        id: UUID, source: WorkspaceFileSystemLocation, expectation: WorkspaceItemMutationExpectation,
        sourceParentExpectation: WorkspaceItemMutationExpectation,
        sourceParentBookmarkData: Data? = nil, sourceParentDisplayURL: URL? = nil, sourceLeafName: String? = nil,
        sourceParentAuthorityExpectation: WorkspaceItemMutationExpectation? = nil,
        sourceParentAuthorityLocation: WorkspaceFileSystemLocation? = nil,
        expectedItemBookmarkData: Data? = nil, expectedItemDisplayURL: URL? = nil,
        expectedItemAuthorityLocation: WorkspaceFileSystemLocation? = nil,
        sessionCommitState: WorkspaceMutationSessionCommitState = .unknown,
        reason: WorkspaceItemMutationFailure, recoveryLocation: WorkspaceFileSystemLocation?,
        reportedTrashURL: URL?, reportedTrashBookmarkData: Data?,
        reportedTrashAuthorityLocation: WorkspaceFileSystemLocation?,
        cleanupState: WorkspaceTrashStagingCleanupState,
        actualStagedExpectation: WorkspaceItemMutationExpectation?,
        actualStagedEntryRecoveryLocation: WorkspaceFileSystemLocation?,
        records: [AppState.WorkspaceTrashSessionRecord], remainingSessionIDs: Set<ObjectIdentifier>
    ) {
        var locs: [AppState.RecoveryLocatorSlot: WorkspaceFileSystemLocation] = [:]
        locs[.trashSrcParent] = sourceParentAuthorityLocation
        locs[.trashItem] = expectedItemAuthorityLocation
        locs[.reportedTrash] = reportedTrashAuthorityLocation
        let cleanup: WorkspaceMutationOperationRecoveryRecord.TrashCleanupState = switch cleanupState {
        case .notCreated: .notCreated
        case let .removalIndeterminate(loc): .removalIndeterminate(relativePath: loc.relativePath)
        case .removed: .removed
        }
        self.init(
            id: id, source: source,
            data: .init(
                sourceRelativePath: source.relativePath, expectation: .init(expectation),
                sourceParentExpectation: .init(sourceParentExpectation),
                sourceParentBookmarkData: sourceParentBookmarkData,
                sourceParentDisplayURL: sourceParentDisplayURL, sourceLeafName: sourceLeafName,
                sourceParentAuthorityExpectation: .init(sourceParentAuthorityExpectation ?? sourceParentExpectation),
                expectedItemBookmarkData: expectedItemBookmarkData,
                expectedItemDisplayURL: expectedItemDisplayURL,
                sessionCommitPhase: sessionCommitState.recordPhase, reason: reason,
                recoveryRelativePath: recoveryLocation?.relativePath,
                reportedTrashURL: reportedTrashURL, reportedTrashBookmarkData: reportedTrashBookmarkData,
                cleanupState: cleanup, actualStagedExpectation: actualStagedExpectation?.recordExpectation,
                actualStagedEntryRecoveryRelativePath: actualStagedEntryRecoveryLocation?.relativePath
            ),
            locations: locs, records: records, remainingSessionIDs: remainingSessionIDs
        )
    }
}
