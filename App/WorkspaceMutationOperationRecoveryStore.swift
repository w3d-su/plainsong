import Foundation

protocol WorkspaceOperationRecoveryPersisting: AnyObject {
    func load() throws -> [WorkspaceMutationOperationRecoveryRecord]
    func upsert(_ record: WorkspaceMutationOperationRecoveryRecord) throws
    func remove(id: UUID) throws
    func quarantineAfterLoadFailure() throws
}

extension WorkspaceOperationRecoveryPersisting {
    func quarantineAfterLoadFailure() throws {}
}

extension WorkspaceMutationOperationRecoveryRecord: WorkspaceMutationRecoveryRecord {
    static let recoveryDirectoryName = "WorkspaceMutationOperationRecovery"
}

typealias WorkspaceMutationOperationRecoveryStore =
    WorkspaceMutationRecoveryRecordStore<WorkspaceMutationOperationRecoveryRecord>

extension WorkspaceMutationRecoveryRecordStore: WorkspaceOperationRecoveryPersisting
    where Record == WorkspaceMutationOperationRecoveryRecord {}
