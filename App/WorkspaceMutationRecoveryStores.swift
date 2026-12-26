import Foundation
import MarkdownCore
import WorkspaceKit

protocol WorkspaceMutationRecoveryRecord: DurablePlistRecord {
    static var recoveryDirectoryName: String { get }
    var updatedAt: Date { get }
}

struct WorkspaceMutationTextRecoveryRecord: WorkspaceMutationRecoveryRecord, Equatable {
    static let recoveryDirectoryName = "WorkspaceMutationTextRecovery"

    enum Reason: String, Codable, Sendable {
        case trash
        case indeterminateMutation
    }

    let id: UUID
    let originalURL: URL
    let fileKind: FileKind
    let revision: Int
    let updatedAt: Date
    let reason: Reason
    let source: String

    private enum CodingKeys: String, CodingKey {
        case id, originalURL, fileKind, revision, updatedAt, reason, sourceUTF8
    }

    init(
        id: UUID = UUID(),
        originalURL: URL,
        fileKind: FileKind,
        source: String,
        revision: Int,
        updatedAt: Date = Date(),
        reason: Reason
    ) {
        self.id = id
        self.originalURL = originalURL
        self.fileKind = fileKind
        self.revision = revision
        self.updatedAt = updatedAt
        self.reason = reason
        self.source = source
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        originalURL = try container.decode(URL.self, forKey: .originalURL)
        fileKind = try container.decode(FileKind.self, forKey: .fileKind)
        revision = try container.decode(Int.self, forKey: .revision)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        reason = try container.decode(Reason.self, forKey: .reason)
        let sourceUTF8 = try container.decode(Data.self, forKey: .sourceUTF8)
        guard let decoded = String(data: sourceUTF8, encoding: .utf8) else {
            throw DecodingError.dataCorruptedError(
                forKey: .sourceUTF8,
                in: container,
                debugDescription: "Recovery source is not valid UTF-8"
            )
        }
        source = decoded
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(originalURL, forKey: .originalURL)
        try container.encode(fileKind, forKey: .fileKind)
        try container.encode(revision, forKey: .revision)
        try container.encode(updatedAt, forKey: .updatedAt)
        try container.encode(reason, forKey: .reason)
        try container.encode(Data(source.utf8), forKey: .sourceUTF8)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id
            && lhs.originalURL == rhs.originalURL
            && lhs.fileKind == rhs.fileKind
            && lhs.revision == rhs.revision
            && lhs.updatedAt == rhs.updatedAt
            && lhs.reason == rhs.reason
            && ExactSourceText.matches(lhs.source, rhs.source)
    }

    func replacingOriginalURL(_ originalURL: URL, updatedAt: Date = Date()) -> Self {
        Self(
            id: id,
            originalURL: originalURL,
            fileKind: FileKind(url: originalURL) ?? fileKind,
            source: source,
            revision: revision,
            updatedAt: updatedAt,
            reason: reason
        )
    }
}

protocol WorkspaceOperationRecoveryPersisting: AnyObject {
    func load() throws -> [WorkspaceMutationOperationRecoveryRecord]
    func upsert(_ record: WorkspaceMutationOperationRecoveryRecord) throws
    func remove(id: UUID) throws
    func quarantineAfterLoadFailure() throws
}

extension WorkspaceOperationRecoveryPersisting {
    func quarantineAfterLoadFailure() throws {}
}

protocol WorkspaceMutationTextRecoveryPersisting: AnyObject {
    func load() throws -> [WorkspaceMutationTextRecoveryRecord]
    func upsert(_ record: WorkspaceMutationTextRecoveryRecord) throws
    func remove(id: UUID) throws
    func quarantine(id: UUID) throws
    func quarantineAfterLoadFailure() throws
}

extension WorkspaceMutationTextRecoveryPersisting {
    func quarantineAfterLoadFailure() throws {}
}

/// Durable recovery plist store backed directly by `WorkspaceKit.DurablePlistStore`.
final class WorkspaceMutationRecoveryRecordStore<Record: WorkspaceMutationRecoveryRecord> {
    static var applicationSupportDirectoryName: String { "Plainsong" }
    static var recoveryDirectoryName: String { Record.recoveryDirectoryName }

    private let store: DurablePlistStore<Record>

    convenience init(fileManager: FileManager = .default) {
        let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)
        let directory = support
            .appendingPathComponent(Self.applicationSupportDirectoryName, isDirectory: true)
            .appendingPathComponent(Self.recoveryDirectoryName, isDirectory: true)
        self.init(directoryURL: directory, fileManager: fileManager, directoryDurabilityBoundaryURL: support)
    }

    init(directoryURL: URL, fileManager _: FileManager = .default, directoryDurabilityBoundaryURL: URL? = nil) {
        store = DurablePlistStore(
            directoryURL: directoryURL,
            directoryDurabilityBoundaryURL: directoryDurabilityBoundaryURL
        )
    }

    func load() throws -> [Record] {
        try store.loadAll().sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt < rhs.updatedAt }
            return lhs.id.uuidString.utf8.lexicographicallyPrecedes(rhs.id.uuidString.utf8)
        }
    }

    func upsert(_ record: Record) throws {
        try store.upsert(record)
    }

    func remove(id: UUID) throws {
        try store.remove(id: id)
    }

    func quarantineAfterLoadFailure() throws {
        _ = try store.quarantineDirectory()
    }

    static func recordFilename(for id: UUID) -> String {
        DurablePlistStore<Record>.recordFilename(for: id)
    }
}

extension WorkspaceMutationRecoveryRecordStore where Record == WorkspaceMutationTextRecoveryRecord {
    func quarantine(id: UUID) throws {
        let filename = "\(Self.recordFilename(for: id))-stop-tracking-\(UUID().uuidString.lowercased()).quarantine"
        try store.quarantineRecord(id: id, as: filename)
    }
}

typealias WorkspaceMutationOperationRecoveryStore =
    WorkspaceMutationRecoveryRecordStore<WorkspaceMutationOperationRecoveryRecord>
typealias WorkspaceMutationTextRecoveryStore =
    WorkspaceMutationRecoveryRecordStore<WorkspaceMutationTextRecoveryRecord>

extension WorkspaceMutationRecoveryRecordStore: WorkspaceOperationRecoveryPersisting
    where Record == WorkspaceMutationOperationRecoveryRecord {}

extension WorkspaceMutationRecoveryRecordStore: WorkspaceMutationTextRecoveryPersisting
    where Record == WorkspaceMutationTextRecoveryRecord {}

final class TransientMutationRecoveryStore<Record: WorkspaceMutationRecoveryRecord> {
    private var records: [UUID: Record] = [:]
    private var quarantinedRecords: [UUID: Record] = [:]

    func load() -> [Record] {
        records.values.sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt < rhs.updatedAt }
            return lhs.id.uuidString.utf8.lexicographicallyPrecedes(rhs.id.uuidString.utf8)
        }
    }

    func upsert(_ record: Record) { records[record.id] = record }
    func remove(id: UUID) { records.removeValue(forKey: id) }
    func quarantine(id: UUID) { quarantinedRecords[id] = records.removeValue(forKey: id) }
    func quarantineAfterLoadFailure() { records.removeAll() }
}

typealias TransientMutationOperationStore =
    TransientMutationRecoveryStore<WorkspaceMutationOperationRecoveryRecord>
typealias TransientMutationTextStore =
    TransientMutationRecoveryStore<WorkspaceMutationTextRecoveryRecord>

extension TransientMutationRecoveryStore: WorkspaceOperationRecoveryPersisting
    where Record == WorkspaceMutationOperationRecoveryRecord {}

extension TransientMutationRecoveryStore: WorkspaceMutationTextRecoveryPersisting
    where Record == WorkspaceMutationTextRecoveryRecord {}
