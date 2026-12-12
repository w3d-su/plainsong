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

    private let sourceUTF8: Data

    var source: String {
        guard let source = String(data: sourceUTF8, encoding: .utf8) else {
            preconditionFailure("A decoded recovery record must contain valid UTF-8")
        }
        return source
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
        sourceUTF8 = Data(source.utf8)
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        originalURL = try container.decode(URL.self, forKey: .originalURL)
        fileKind = try container.decode(FileKind.self, forKey: .fileKind)
        revision = try container.decode(Int.self, forKey: .revision)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        reason = try container.decode(Reason.self, forKey: .reason)
        sourceUTF8 = try container.decode(Data.self, forKey: .sourceUTF8)

        guard String(data: sourceUTF8, encoding: .utf8) != nil else {
            throw DecodingError.dataCorruptedError(
                forKey: .sourceUTF8,
                in: container,
                debugDescription: "Recovery source is not valid UTF-8"
            )
        }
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
