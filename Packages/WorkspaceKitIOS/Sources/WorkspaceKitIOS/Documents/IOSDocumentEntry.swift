import Foundation
import MarkdownCore
import WorkspaceCore

struct IOSDocumentSaveOperation: Sendable {
    let sequence: UInt64
    let operationID: UUID
    let snapshotText: String
    let capturedVersion: Int
    let accessGeneration: UInt64
    let identity: IOSDocumentIdentity
    let allowsClosing: Bool
}

@MainActor
final class IOSDocumentEntry {
    let identity: IOSDocumentIdentity
    let resourceKey: IOSDocumentResourceKey
    let queue = IOSDocumentWriteQueue()
    var session: DocumentSession?
    var location: IOSFileLocation
    var accessGeneration: UInt64
    var lease: any IOSWorkspaceAccessLease
    var filePort: any IOSDocumentFilePort
    var state: IOSDocumentState
    var superseded = false
    var fenced = false
    var cloudResolution: Progress?
    var hasUnresolvedVersions = false
    var allowsProviderWrite: Bool
    var closed = false
    var isClosing = false
    var isRetiring = false
    var portClosed = false
    var closeTask: Task<IOSDocumentCloseOutcome, Error>?
    var retirementTask: Task<IOSDocumentCloseOutcome, Error>?
    var externalReadTasks: [UUID: Task<Void, Never>] = [:]
    var lastPersistedText: String?
    var inFlightText: String?
    var lastAcknowledgedSequence: UInt64 = 0
    var nextSequence: UInt64 = 0
    var openWaiters: [CheckedContinuation<IOSDocumentHandle, Error>] = []
    var openFinished = false
    var openFailure: Error?
    var textTask: Task<Void, Never>?
    var autosaveTask: Task<Void, Never>?
    var autosaveGeneration: UInt64 = 0
    var externalToken: UUID?
    /// Leases of opens that joined this entry, released with `lease` when it closes.
    var coalescedLeases: [any IOSWorkspaceAccessLease] = []
    var hasDeferredExternalChange = false
    /// The latest write permission notice received before the first session exists.
    var deferredOpeningWritableNotice = false
    var openingReadbackFailed = false
    /// An open published at the readback limit still owes a read of its last notice. Until
    /// a read completes, a failed one leaves the snapshot an untouched opening snapshot.
    var awaitsOpeningVerification = false

    var isUntouchedOpeningSnapshot: Bool {
        openingReadbackFailed && session?.version == 0 && session?.isDirty == false
    }

    var needsCloseRecovery: Bool {
        session?.isDirty == true || (fenced && !isUntouchedOpeningSnapshot)
    }

    var pendingProposal: IOSDocumentReloadProposal?
    var explicitReloadOperationID: UUID?
    var providerAvailabilityGeneration: UInt64 = 0
    var checkpoint: IOSRecoveryRecord?
    var retainedDraft: IOSRecoveryRecord?
    var recoveryReceipt: IOSRecoveryReceipt?
    var lastAcknowledgement: IOSSaveAcknowledgement?

    init(
        identity: IOSDocumentIdentity,
        resourceKey: IOSDocumentResourceKey,
        location: IOSFileLocation,
        lease: any IOSWorkspaceAccessLease,
        filePort: any IOSDocumentFilePort,
        allowsProviderWrite: Bool
    ) {
        self.identity = identity
        self.resourceKey = resourceKey
        self.location = location
        accessGeneration = location.accessGeneration
        self.lease = lease
        self.filePort = filePort
        self.allowsProviderWrite = allowsProviderWrite
        state = .opening(accessGeneration: location.accessGeneration)
    }

    func handle() -> IOSDocumentHandle? {
        guard let session else { return nil }
        return IOSDocumentHandle(identity: identity, session: session, location: location)
    }

    func awaitReady() async throws -> IOSDocumentHandle {
        if openFinished {
            if let handle = handle() {
                return handle
            }
            throw openFailure ?? IOSDocumentFailure.unavailable
        }
        return try await withCheckedThrowingContinuation { continuation in
            openWaiters.append(continuation)
        }
    }
}
