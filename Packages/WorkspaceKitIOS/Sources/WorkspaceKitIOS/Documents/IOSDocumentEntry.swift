import Foundation
import MarkdownCore
import WorkspaceCore

enum IOSDocumentFileWriteDisposition: Equatable, Sendable {
    case stored, failed, indeterminate
}

struct IOSDocumentFileOpenResult: Sendable {
    var data: Data
    var canWrite: Bool
}

enum IOSDocumentFileEvent: Equatable, Sendable {
    case externalChange
    case deleted
    case writePermissionChanged(Bool)
    case providerStateChanged
    case unresolvedVersions
    case downloading
    case offline
    /// UIDocument relocated a file on its own. The new URL is not a grant.
    case unexpectedRelocation(oldURL: URL, newURL: URL)
}

/// The store's only document file seam. Production uses UIDocument. Tests supply a gate.
/// Callbacks must not wrap another NSFileCoordinator around UIDocument's own read or write.
@MainActor
protocol IOSDocumentFilePort: AnyObject {
    var fileURL: URL { get }
    var canWrite: Bool { get }
    func open() async throws -> IOSDocumentFileOpenResult
    func create(snapshot: Data) async throws
    func save(
        snapshot: Data, operationID: UUID,
        completion: @escaping @MainActor @Sendable (IOSDocumentFileWriteDisposition) -> Void
    )
    func close() async throws
    func setHandler(_ handler: (@MainActor @Sendable (IOSDocumentFileEvent) -> Void)?)
}

/// UTF-8 only; zero-alloc round-trip verification via `text.utf8.elementsEqual(data)`.
public enum IOSDocumentTextCodec {
    public static func decode(_ data: Data) -> String? {
        guard let text = String(data: data, encoding: .utf8),
              text.utf8.elementsEqual(data)
        else { return nil }
        return text
    }

    public static func encode(_ text: String) -> Data {
        Data(text.utf8)
    }
}

/// Autosave uses the existing one-second delay. Background flush is bounded and does not
/// claim a provider write finished after the budget.
public struct IOSDocumentTiming: Sendable, Equatable {
    public var autosaveDelayNanoseconds: UInt64
    public var backgroundFlushNanoseconds: UInt64

    public init(autosaveDelayNanoseconds: UInt64, backgroundFlushNanoseconds: UInt64) {
        self.autosaveDelayNanoseconds = autosaveDelayNanoseconds
        self.backgroundFlushNanoseconds = backgroundFlushNanoseconds
    }

    public static let production = IOSDocumentTiming(
        autosaveDelayNanoseconds: 1_000_000_000,
        backgroundFlushNanoseconds: 5_000_000_000
    )
}

/// Live store authority for a proposal that an editor may have deferred earlier.
public enum IOSDocumentReloadAdmission: Equatable, Sendable {
    case installable, held
    case refused(IOSDocumentReloadRefusal)
}

/// An implementation capability in addition to the frozen document-store facade.
/// A deferred proposal must recheck its owner immediately before native installation.
@MainActor
public protocol IOSDocumentReloadAdmitting: AnyObject {
    func reloadAdmission(for proposal: IOSDocumentReloadProposal) -> IOSDocumentReloadAdmission
}

/// One provider resource, or one exact path when the provider gave no stable id.
///
/// Unicode spelling is the UTF-8 bytes of `relativePath`. Swift string equality is not
/// the authority, and a shared root URL is not a shared writer.
struct IOSDocumentResourceKey: Hashable, Sendable {
    enum Discriminator: Hashable, Sendable {
        case resource(Data)
        case unscopedPath(Data)
    }

    let workspaceID: UUID
    let discriminator: Discriminator

    init(location: IOSFileLocation) {
        workspaceID = location.workspaceID.rawValue
        if let resourceID = location.resourceID {
            discriminator = .resource(resourceID.rawValue)
        } else {
            discriminator = .unscopedPath(Data(location.relativePath.utf8))
        }
    }
}

/// Serializes provider saves for one entry without cancelling already-issued provider writes.
@MainActor
final class IOSDocumentWriteQueue {
    private var tail: Task<Void, Never>?

    func enqueue(_ body: @escaping @MainActor () async -> Void) {
        let previous = tail
        let next = Task { @MainActor in
            await previous?.value
            await Task.yield()
            await body()
        }
        tail = next
    }

    func drain() async {
        await tail?.value
    }
}

struct IOSDocumentSaveOperation: Sendable {
    let sequence: UInt64
    let operationID: UUID
    let snapshotText: String
    let capturedVersion: Int
    let accessGeneration: UInt64
    let identity: IOSDocumentIdentity
    let allowsClosing: Bool
}

struct IOSDocumentRetryOpenSignal: Error {}

/// Algebraic lifecycle phase replacing overlapping open/closing/retiring/closed/superseded flags.
@MainActor
enum IOSDocumentEntryPhase {
    case opening(waiters: [(UUID, CheckedContinuation<IOSDocumentHandle, Error>)])
    case openFailed(Error)
    case active
    case closing
    case retiring
    case closed(superseded: Bool)
}

@MainActor
final class IOSDocumentEntry {
    let identity: IOSDocumentIdentity
    let resourceKey: IOSDocumentResourceKey
    let queue = IOSDocumentWriteQueue()
    var phase: IOSDocumentEntryPhase = .opening(waiters: [])
    var session: DocumentSession?
    var location: IOSFileLocation
    var accessGeneration: UInt64
    var lease: any IOSWorkspaceAccessLease
    var filePort: any IOSDocumentFilePort
    var state: IOSDocumentState
    var fenced = false
    var cloudResolution: Progress?
    var hasUnresolvedVersions = false
    var allowsProviderWrite: Bool
    var receivedReadOnlyDuringOpen = false
    var portClosed = false
    var closeTask: Task<IOSDocumentCloseOutcome, Error>?
    var retirementTask: Task<IOSDocumentCloseOutcome, Error>?
    var conflictTask: Task<Void, Never>?
    var externalReadTasks: [UUID: Task<Void, Never>] = [:]
    var lastPersistedText: String?
    var inFlightText: String?
    var lastAcknowledgedSequence: UInt64 = 0
    var nextSequence: UInt64 = 0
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
    var pendingProposal: IOSDocumentReloadProposal?
    var explicitReloadOperationID: UUID?
    var providerAvailabilityGeneration: UInt64 = 0
    var checkpoint: IOSRecoveryRecord?
    var durableCheckpointIDs: [UUID: Int] = [:]
    var retainedDraft: IOSRecoveryRecord?
    var recoveryReceipt: IOSRecoveryReceipt?
    var lastAcknowledgement: IOSSaveAcknowledgement?

    init(
        identity: IOSDocumentIdentity, resourceKey: IOSDocumentResourceKey,
        location: IOSFileLocation, lease: any IOSWorkspaceAccessLease,
        filePort: any IOSDocumentFilePort, allowsProviderWrite: Bool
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

    var closed: Bool {
        if case .closed = phase { return true }
        return false
    }

    var superseded: Bool {
        if case .closed(true) = phase { return true }
        return false
    }

    var isClosing: Bool {
        if case .closing = phase { return true }
        if case .retiring = phase { return true }
        return false
    }

    var isRetiring: Bool {
        if case .retiring = phase { return true }
        return false
    }

    var openFinished: Bool {
        if case .opening = phase { return false }
        return true
    }

    var openWaiters: [CheckedContinuation<IOSDocumentHandle, Error>] {
        if case let .opening(waiters) = phase { return waiters.map(\.1) }
        return []
    }

    var isUntouchedOpeningSnapshot: Bool {
        openingReadbackFailed && session?.version == 0 && session?.isDirty == false
    }

    var needsCloseRecovery: Bool {
        session?.isDirty == true || (fenced && !isUntouchedOpeningSnapshot)
    }

    func handle() -> IOSDocumentHandle? {
        session.map { IOSDocumentHandle(identity: identity, session: $0, location: location) }
    }

    /// Cancellation-aware waiter for coalesced opens.
    func awaitReady() async throws -> IOSDocumentHandle {
        try Task.checkCancellation()
        switch phase {
        case .opening:
            let waiterID = UUID()
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    switch self.phase {
                    case var .opening(waiters):
                        waiters.append((waiterID, continuation))
                        self.phase = .opening(waiters: waiters)
                    case let .openFailed(error):
                        continuation.resume(throwing: error)
                    default:
                        if let handle = self.handle() {
                            continuation.resume(returning: handle)
                        } else {
                            continuation.resume(throwing: IOSDocumentFailure.unavailable)
                        }
                    }
                }
            } onCancel: {
                Task { @MainActor [weak self] in self?.cancelOpenWaiter(waiterID) }
            }
        case let .openFailed(error):
            throw error
        default:
            guard let handle = handle() else { throw IOSDocumentFailure.unavailable }
            return handle
        }
    }

    func resolveOpenWaiters(with result: Result<IOSDocumentHandle, Error>) {
        guard case let .opening(waiters) = phase else { return }
        switch result {
        case .success:
            phase = .active
        case let .failure(error):
            phase = .openFailed(error)
        }
        for (_, waiter) in waiters {
            waiter.resume(with: result)
        }
    }

    private func cancelOpenWaiter(_ waiterID: UUID) {
        guard case var .opening(waiters) = phase,
              let idx = waiters.firstIndex(where: { $0.0 == waiterID })
        else { return }
        let removed = waiters.remove(at: idx)
        phase = .opening(waiters: waiters)
        removed.1.resume(throwing: CancellationError())
    }
}
