import EditorKit
import Foundation
import MarkdownCore
import WorkspaceKit

extension URL {
    func matchesPath(_ other: URL) -> Bool {
        isFileURL && other.isFileURL
            && path(percentEncoded: false).utf8.elementsEqual(other.path(percentEncoded: false).utf8)
    }
}

/// Per-session state consolidated onto `AppDocumentRegistry`.
struct ManagedSessionRecord {
    var bindingID: EditorDocumentBindingID?
    var writerInstallation: EditorDocumentBindingInstallation?
    var lifecycleGeneration: UInt64 = 0
    var externalDiskEventGeneration: UInt64 = 0
    var autosaveTask: SessionBackgroundTask?
    var externalReloadTask: ExternalReloadTask?
    var externalDiskInspectionTask: ExternalDiskInspectionTask?
    var pendingExternalReloadApplication: PendingExternalReloadApplication?
    var cleanDetachedRecord: CleanDetachedSessionRecord?
    var anchoredFileBinding: AnchoredWorkspaceSessionFileBinding?
    var unanchoredOwnershipProof: UnanchoredManagedSessionOwnershipProof?
    var imageAssetAuthority: RetainedEditorImageAssetDocumentAuthority?
    var indeterminateWrite: WorkspaceIndeterminateFileWrite?
    var indeterminateWriteContext: IndeterminateSessionWriteContext?
    var hasMutationWriteFence = false
    var isSaveAsPanelOpen = false
    var hasIndeterminateMutation = false
    var mutationRecoveryID: UUID?
    var textRecoveryContext: WorkspaceMutationTextRecoveryContext?
    var textRecoveryTask: Task<Void, Never>?
    var retainedAuthorityOwners: [RetiredWorkspaceAuthorityOwner] = []

    var isEmpty: Bool {
        bindingID == nil && writerInstallation == nil && lifecycleGeneration == 0
            && externalDiskEventGeneration == 0 && autosaveTask == nil
            && externalReloadTask == nil && externalDiskInspectionTask == nil
            && pendingExternalReloadApplication == nil && cleanDetachedRecord == nil
            && anchoredFileBinding == nil && unanchoredOwnershipProof == nil
            && imageAssetAuthority == nil && indeterminateWrite == nil
            && indeterminateWriteContext == nil && !hasMutationWriteFence
            && !isSaveAsPanelOpen && !hasIndeterminateMutation
            && mutationRecoveryID == nil && textRecoveryContext == nil
            && textRecoveryTask == nil && retainedAuthorityOwners.isEmpty
    }

    mutating func clearRetainedOwnership() {
        anchoredFileBinding = nil
        unanchoredOwnershipProof = nil
        imageAssetAuthority = nil
        indeterminateWrite = nil
        indeterminateWriteContext = nil
        hasIndeterminateMutation = false
    }
}

/// Per-URL external-change & disk-metadata state consolidated onto `AppDocumentRegistry`.
struct ManagedURLRecord {
    var warmSession: DocumentSession?
    var retiredSession: RetiredEditorDocumentSession?
    var lastKnownDiskHash: String?
    var lastKnownDiskModificationDate: Date?
    var pendingExternalText: String?
    var pendingExternalFileVersion: ObservedRetainedFileVersion?
    var deferredExternalResolution: DeferredExternalChangeResolution?
    var externalResolutionIntentCapture: ExternalResolutionIntentCapture?
    var isDetached = false

    var isEmpty: Bool {
        warmSession == nil && retiredSession == nil && lastKnownDiskHash == nil
            && lastKnownDiskModificationDate == nil && pendingExternalText == nil
            && pendingExternalFileVersion == nil && deferredExternalResolution == nil
            && externalResolutionIntentCapture == nil && !isDetached
    }

    mutating func clearExternalState() {
        pendingExternalText = nil
        pendingExternalFileVersion = nil
        deferredExternalResolution = nil
        externalResolutionIntentCapture = nil
        lastKnownDiskHash = nil
        lastKnownDiskModificationDate = nil
        isDetached = false
    }
}

/// Consolidated per-session and per-URL O(1) state store owned by `AppDocumentRegistry`.
struct ManagedSessionTable {
    private(set) var sessions: [ObjectIdentifier: ManagedSessionRecord] = [:]
    private(set) var urls: [URL: ManagedURLRecord] = [:]

    subscript(session id: ObjectIdentifier) -> ManagedSessionRecord {
        get { sessions[id] ?? ManagedSessionRecord() }
        set { sessions[id] = newValue.isEmpty ? nil : newValue }
    }

    subscript(url key: URL) -> ManagedURLRecord {
        get { urls[key] ?? ManagedURLRecord() }
        set { urls[key] = newValue.isEmpty ? nil : newValue }
    }

    mutating func clearCleanDetachedRecords(forStateURL url: URL) {
        for (id, var record) in sessions where record.cleanDetachedRecord?.stateURL == url {
            record.cleanDetachedRecord = nil
            self[session: id] = record
        }
    }

    mutating func clearAllWarmSessions() {
        for url in Array(urls.keys) {
            self[url: url].warmSession = nil
        }
    }

    mutating func cancelAllTasksAndStopRetiredOwners() {
        for record in sessions.values {
            record.externalReloadTask?.task.cancel()
            record.externalDiskInspectionTask?.task.cancel()
            record.autosaveTask?.task.cancel()
            record.textRecoveryTask?.cancel()
        }
        var stopped: Set<ObjectIdentifier> = []
        for record in urls.values {
            for owner in record.retiredSession?.securityScopedAuthorityOwners ?? []
                where stopped.insert(ObjectIdentifier(owner)).inserted
            {
                owner.stop()
            }
        }
    }
}
