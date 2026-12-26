import Foundation
import MarkdownCore
import WorkspaceKit

protocol WorkspaceMutationRecoveryRecord: DurablePlistRecord {
    static var recoveryDirectoryName: String { get }
    var updatedAt: Date { get }
}

struct WorkspaceMutationTextRecoveryRecord: WorkspaceMutationRecoveryRecord, Equatable {
    static let recoveryDirectoryName = "WorkspaceMutationTextRecovery"
    enum Reason: String, Codable, Sendable { case trash, indeterminateMutation }

    let id: UUID, originalURL: URL, fileKind: FileKind, revision: Int, updatedAt: Date, reason: Reason, source: String

    private enum CodingKeys: String, CodingKey {
        case id, originalURL, fileKind, revision, updatedAt, reason, sourceUTF8
    }

    init(
        id: UUID = UUID(), originalURL: URL, fileKind: FileKind, source: String,
        revision: Int, updatedAt: Date = Date(), reason: Reason
    ) {
        self.id = id; self.originalURL = originalURL; self.fileKind = fileKind; self.source = source
        self.revision = revision; self.updatedAt = updatedAt; self.reason = reason
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        originalURL = try container.decode(URL.self, forKey: .originalURL)
        fileKind = try container.decode(FileKind.self, forKey: .fileKind)
        revision = try container.decode(Int.self, forKey: .revision)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        reason = try container.decode(Reason.self, forKey: .reason)
        guard let decoded = try String(data: container.decode(Data.self, forKey: .sourceUTF8), encoding: .utf8) else {
            throw DecodingError.dataCorruptedError(
                forKey: .sourceUTF8, in: container, debugDescription: "Recovery source is not valid UTF-8"
            )
        }
        source = decoded
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id); try container.encode(originalURL, forKey: .originalURL)
        try container.encode(fileKind, forKey: .fileKind); try container.encode(revision, forKey: .revision)
        try container.encode(updatedAt, forKey: .updatedAt); try container.encode(reason, forKey: .reason)
        try container.encode(Data(source.utf8), forKey: .sourceUTF8)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.originalURL == rhs.originalURL && lhs.fileKind == rhs.fileKind
            && lhs.revision == rhs.revision && lhs.updatedAt == rhs.updatedAt
            && lhs.reason == rhs.reason && ExactSourceText.matches(lhs.source, rhs.source)
    }

    func replacingOriginalURL(_ originalURL: URL, updatedAt: Date = Date()) -> Self {
        .init(
            id: id, originalURL: originalURL, fileKind: FileKind(url: originalURL) ?? fileKind,
            source: source, revision: revision, updatedAt: updatedAt, reason: reason
        )
    }
}

struct WorkspaceMutationOperationRecoveryRecord: WorkspaceMutationRecoveryRecord, Equatable {
    static let recoveryDirectoryName = "WorkspaceMutationOperationRecovery"

    struct Expectation: Codable, Equatable, Sendable {
        let device: UInt64, inode: UInt64, kind: WorkspaceFileSystemItemKind
        init(device: UInt64, inode: UInt64, kind: WorkspaceFileSystemItemKind) {
            self.device = device; self.inode = inode; self.kind = kind
        }

        init(_ exp: ItemExp) {
            device = exp.identity.device; inode = exp.identity.inode; kind = exp.kind
        }

        var runtimeValue: ItemExp {
            .init(identity: .init(device: device, inode: inode), kind: kind)
        }
    }

    enum Payload: Codable, Equatable, Sendable {
        case creation(Creation), relocation(Relocation), trash(Trash)

        var relativePaths: [String] {
            switch self {
            case let .creation(ctx):
                var paths = [ctx.destinationRelativePath]
                if case let .removalIndeterminate(path) = ctx.recoveryState { paths.append(path) }
                if case let .retained(path) = ctx.recoveryState { paths.append(path) }
                if let src = ctx.publicationSourceRelativePath { paths.append(src) }
                return paths
            case let .relocation(ctx): return [ctx.sourceRelativePath, ctx.destinationRelativePath]
            case let .trash(ctx):
                var paths = [ctx.sourceRelativePath]
                    + [ctx.recoveryRelativePath, ctx.actualStagedEntryRecoveryRelativePath].compactMap(\.self)
                if case let .removalIndeterminate(path) = ctx.cleanupState { paths.append(path) }
                return paths
            }
        }
    }

    enum CreationKind: String, Codable, Sendable { case file, folder }
    enum CreationPublicationPhase: String, Codable, Equatable, Sendable { case planned, prepared, committedCleanup }
    enum CreationRecoveryState: Codable, Equatable, Sendable {
        case none, removalIndeterminate(relativePath: String), retained(relativePath: String), unknown
    }

    enum SessionCommitPhase: String, Codable, Equatable, Sendable { case pendingSessionCommit, committedCleanup }
    typealias RelocationSessionCommitPhase = SessionCommitPhase
    typealias TrashSessionCommitPhase = SessionCommitPhase
    enum TrashCleanupState: Codable, Equatable, Sendable {
        case notCreated, removalIndeterminate(relativePath: String), removed
    }

    struct Creation: Codable, Equatable, Sendable {
        let destinationRelativePath: String, kind: CreationKind
        var parentExpectation: Expectation?; var destinationParentBookmarkData: Data?
        var destinationParentDisplayURL: URL?; var destinationLeafName: String?
        var destinationParentAuthorityExpectation: Expectation?; var publicationPhase: CreationPublicationPhase?
        var isPlanned: Bool?; var expectedCreatedItem: Expectation?
        var createdItemBookmarkData: Data?; var createdItemDisplayURL: URL?
        var reason: WorkspaceItemMutationFailure, recoveryState: CreationRecoveryState
        var recoveryExpectation: Expectation?; var publicationSourceRelativePath: String?
        var actualPublishedExpectation: Expectation?
        var destinationLocatorParentExpectation: Expectation? {
            destinationParentAuthorityExpectation ?? parentExpectation
        }

        mutating func applyDurableLocators(from other: Self) {
            destinationParentBookmarkData = other.destinationParentBookmarkData
            destinationParentDisplayURL = other.destinationParentDisplayURL
            destinationLeafName = other.destinationLeafName
            destinationParentAuthorityExpectation = other.destinationLocatorParentExpectation
            publicationPhase = other.publicationPhase
            createdItemBookmarkData = other.createdItemBookmarkData
            createdItemDisplayURL = other.createdItemDisplayURL
        }
    }

    struct Relocation: Codable, Equatable, Sendable {
        let sourceRelativePath: String, destinationRelativePath: String
        let expectation: Expectation, sourceParentExpectation: Expectation, destinationParentExpectation: Expectation
        var sourceParentBookmarkData: Data?; var sourceParentDisplayURL: URL?; var sourceLeafName: String?
        var sourceParentAuthorityExpectation: Expectation?; var destinationParentBookmarkData: Data?
        var destinationParentDisplayURL: URL?; var destinationLeafName: String?
        var destinationParentAuthorityExpectation: Expectation?; var relocatedItemBookmarkData: Data?
        var relocatedItemDisplayURL: URL?; var sessionCommitPhase: SessionCommitPhase?
        var reason: WorkspaceItemMutationFailure; var actualMovedExpectation: Expectation?
        var sourceLocatorParentExpectation: Expectation {
            sourceParentAuthorityExpectation ?? sourceParentExpectation
        }

        var destinationLocatorParentExpectation: Expectation {
            destinationParentAuthorityExpectation ?? destinationParentExpectation
        }

        mutating func mergeDurableLocators(from other: Self) {
            sourceParentBookmarkData = other.sourceParentBookmarkData ?? sourceParentBookmarkData
            sourceParentDisplayURL = other.sourceParentDisplayURL ?? sourceParentDisplayURL
            destinationParentBookmarkData = other.destinationParentBookmarkData ?? destinationParentBookmarkData
            destinationParentDisplayURL = other.destinationParentDisplayURL ?? destinationParentDisplayURL
            relocatedItemBookmarkData = other.relocatedItemBookmarkData ?? relocatedItemBookmarkData
            relocatedItemDisplayURL = other.relocatedItemDisplayURL ?? relocatedItemDisplayURL
        }
    }

    struct Trash: Codable, Equatable, Sendable {
        let sourceRelativePath: String, expectation: Expectation, sourceParentExpectation: Expectation
        var sourceParentBookmarkData: Data?; var sourceParentDisplayURL: URL?; var sourceLeafName: String?
        var sourceParentAuthorityExpectation: Expectation?; var expectedItemBookmarkData: Data?
        var expectedItemDisplayURL: URL?; var sessionCommitPhase: SessionCommitPhase?
        var reason: WorkspaceItemMutationFailure; var recoveryRelativePath: String?
        var reportedTrashURL: URL?; var reportedTrashBookmarkData: Data?; var cleanupState: TrashCleanupState
        var actualStagedExpectation: Expectation?; var actualStagedEntryRecoveryRelativePath: String?
        var sourceLocatorParentExpectation: Expectation {
            sourceParentAuthorityExpectation ?? sourceParentExpectation
        }

        mutating func applyDurableLocators(from other: Self) {
            sourceParentBookmarkData = other.sourceParentBookmarkData
            sourceParentDisplayURL = other.sourceParentDisplayURL
            sourceLeafName = other.sourceLeafName
            sourceParentAuthorityExpectation = other.sourceLocatorParentExpectation
            expectedItemBookmarkData = other.expectedItemBookmarkData
            expectedItemDisplayURL = other.expectedItemDisplayURL
            reportedTrashURL = other.reportedTrashURL
            reportedTrashBookmarkData = other.reportedTrashBookmarkData
            sessionCommitPhase = other.sessionCommitPhase
        }
    }

    let id: UUID, updatedAt: Date, rootBookmarkData: Data, rootDisplayURL: URL
    let rootExpectation: Expectation, payload: Payload, textRecoveryRecords: [TextRecord]

    var operation: WorkspaceMutationRecoveryOperation {
        switch payload {
        case .creation: .creation
        case .relocation: .relocation
        case .trash: .trash
        }
    }

    var sourceURL: URL {
        let path = switch payload {
        case let .creation(ctx): ctx.destinationRelativePath
        case let .relocation(ctx): ctx.sourceRelativePath
        case let .trash(ctx): ctx.sourceRelativePath
        }
        return rootDisplayURL.appendingPathComponent(path, isDirectory: false)
    }

    var workspaceOwnedCandidateDisplayURLs: [URL] {
        var retained: [URL] = []
        func add(_ dir: URL?, _ leaf: String?, isDir: Bool = false) {
            if let dir, let leaf { retained.append(dir.appendingPathComponent(leaf, isDirectory: isDir)) }
        }
        switch payload {
        case let .creation(ctx):
            if let item = ctx.createdItemDisplayURL { retained.append(item) }
            add(ctx.destinationParentDisplayURL, ctx.destinationLeafName, isDir: ctx.kind == .folder)
        case let .relocation(ctx):
            add(ctx.sourceParentDisplayURL, ctx.sourceLeafName)
            add(ctx.destinationParentDisplayURL, ctx.destinationLeafName)
            if let item = ctx.relocatedItemDisplayURL { retained.append(item) }
        case let .trash(ctx):
            add(ctx.sourceParentDisplayURL, ctx.sourceLeafName)
            retained += [ctx.expectedItemDisplayURL, ctx.reportedTrashURL].compactMap(\.self)
        }
        return payload.relativePaths.map { rootDisplayURL.appendingPathComponent($0, isDirectory: false) }
            + retained + textRecoveryRecords.map(\.originalURL)
    }

    func replacingPayload(_ payload: Payload, textRecoveryRecords: [TextRecord], updatedAt: Date = Date()) -> Self {
        .init(
            id: id, updatedAt: updatedAt, rootBookmarkData: rootBookmarkData, rootDisplayURL: rootDisplayURL,
            rootExpectation: rootExpectation, payload: payload, textRecoveryRecords: textRecoveryRecords
        )
    }

    func replacingRootBookmark(_ bookmark: Data, rootDisplayURL: URL, updatedAt: Date = Date()) -> Self {
        .init(
            id: id, updatedAt: updatedAt, rootBookmarkData: bookmark, rootDisplayURL: rootDisplayURL,
            rootExpectation: rootExpectation, payload: payload, textRecoveryRecords: textRecoveryRecords
        )
    }
}

extension WorkspaceItemMutationExpectation {
    var recordExpectation: RecExp {
        .init(self)
    }
}

protocol WorkspaceOperationRecoveryPersisting: AnyObject {
    func load() throws -> [OpRecord]
    func upsert(_ record: OpRecord) throws
    func remove(id: UUID) throws
    func quarantineAfterLoadFailure() throws
}

extension WorkspaceOperationRecoveryPersisting { func quarantineAfterLoadFailure() throws {} }

protocol WorkspaceMutationTextRecoveryPersisting: AnyObject {
    func load() throws -> [TextRecord]
    func upsert(_ record: TextRecord) throws
    func remove(id: UUID) throws
    func quarantine(id: UUID) throws
    func quarantineAfterLoadFailure() throws
}

extension WorkspaceMutationTextRecoveryPersisting { func quarantineAfterLoadFailure() throws {} }

final class WorkspaceMutationRecoveryRecordStore<Record: WorkspaceMutationRecoveryRecord> {
    static var applicationSupportDirectoryName: String {
        "Plainsong"
    }

    static var recoveryDirectoryName: String {
        Record.recoveryDirectoryName
    }

    private let store: DurablePlistStore<Record>

    convenience init(fileManager: FileManager = .default) {
        let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)
        let dir = support.appendingPathComponent(Self.applicationSupportDirectoryName, isDirectory: true)
            .appendingPathComponent(Self.recoveryDirectoryName, isDirectory: true)
        self.init(directoryURL: dir, fileManager: fileManager, directoryDurabilityBoundaryURL: support)
    }

    init(directoryURL: URL, fileManager _: FileManager = .default, directoryDurabilityBoundaryURL: URL? = nil) {
        store = DurablePlistStore(
            directoryURL: directoryURL,
            directoryDurabilityBoundaryURL: directoryDurabilityBoundaryURL
        )
    }

    func load() throws -> [Record] {
        try sortRecoveryRecords(store.loadAll())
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

extension WorkspaceMutationRecoveryRecordStore where Record == TextRecord {
    func quarantine(id: UUID) throws {
        try store.quarantineRecord(
            id: id, as: "\(Self.recordFilename(for: id))-stop-tracking-\(UUID().uuidString.lowercased()).quarantine"
        )
    }
}

typealias WorkspaceMutationOperationRecoveryStore = WorkspaceMutationRecoveryRecordStore<OpRecord>
typealias WorkspaceMutationTextRecoveryStore = WorkspaceMutationRecoveryRecordStore<TextRecord>

extension WorkspaceMutationRecoveryRecordStore: WorkspaceOperationRecoveryPersisting where Record == OpRecord {}
extension WorkspaceMutationRecoveryRecordStore: WorkspaceMutationTextRecoveryPersisting where Record == TextRecord {}

final class TransientMutationRecoveryStore<Record: WorkspaceMutationRecoveryRecord> {
    private var records: [UUID: Record] = [:], quarantinedRecords: [UUID: Record] = [:]
    func load() -> [Record] {
        sortRecoveryRecords(Array(records.values))
    }

    func upsert(_ record: Record) {
        records[record.id] = record
    }

    func remove(id: UUID) {
        records.removeValue(forKey: id)
    }

    func quarantine(id: UUID) {
        quarantinedRecords[id] = records.removeValue(forKey: id)
    }

    func quarantineAfterLoadFailure() {
        records.removeAll()
    }
}

typealias TransientMutationOperationStore = TransientMutationRecoveryStore<OpRecord>
typealias TransientMutationTextStore = TransientMutationRecoveryStore<TextRecord>

extension TransientMutationRecoveryStore: WorkspaceOperationRecoveryPersisting where Record == OpRecord {}
extension TransientMutationRecoveryStore: WorkspaceMutationTextRecoveryPersisting where Record == TextRecord {}

private func sortRecoveryRecords<Record: WorkspaceMutationRecoveryRecord>(_ records: [Record]) -> [Record] {
    records.sorted {
        $0.updatedAt != $1.updatedAt
            ? $0.updatedAt < $1.updatedAt
            : $0.id.uuidString.utf8.lexicographicallyPrecedes($1.id.uuidString.utf8)
    }
}
