import Foundation
import MarkdownCore

struct WorkspaceMutationTextRecoveryRecord: Codable, Equatable, Identifiable {
    enum Reason: String, Codable {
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
        case id
        case originalURL
        case fileKind
        case revision
        case updatedAt
        case reason
        case sourceUTF8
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

        guard let decodedSource = String(data: sourceUTF8, encoding: .utf8) else {
            throw DecodingError.dataCorruptedError(
                forKey: .sourceUTF8,
                in: container,
                debugDescription: "Recovery source is not valid UTF-8"
            )
        }
        source = decodedSource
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

    func replacingOriginalURL(
        _ originalURL: URL,
        updatedAt: Date = Date()
    ) -> WorkspaceMutationTextRecoveryRecord {
        WorkspaceMutationTextRecoveryRecord(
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

extension WorkspaceMutationTextRecoveryRecord: WorkspaceMutationRecoveryRecord {
    static let recoveryDirectoryName = "WorkspaceMutationTextRecovery"
}

typealias WorkspaceMutationTextRecoveryStore = WorkspaceMutationRecoveryRecordStore<WorkspaceMutationTextRecoveryRecord>

extension WorkspaceMutationRecoveryRecordStore: WorkspaceMutationTextRecoveryPersisting
    where Record == WorkspaceMutationTextRecoveryRecord {}
