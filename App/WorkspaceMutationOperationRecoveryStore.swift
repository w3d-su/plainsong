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

final class WorkspaceMutationOperationRecoveryStore: WorkspaceOperationRecoveryPersisting {
    static let applicationSupportDirectoryName = "Plainsong"
    static let recoveryDirectoryName = "WorkspaceMutationOperationRecovery"

    private let directoryURL: URL
    private let directoryDurabilityBoundaryURL: URL
    private let fileManager: FileManager
    private let encoder: PropertyListEncoder
    private let decoder: PropertyListDecoder
    private var didDurablyEnsureRecoveryDirectory = false

    convenience init(fileManager: FileManager = .default) {
        let applicationSupportURL = fileManager.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)
        let directoryURL = applicationSupportURL
            .appendingPathComponent(Self.applicationSupportDirectoryName, isDirectory: true)
            .appendingPathComponent(Self.recoveryDirectoryName, isDirectory: true)
        self.init(
            directoryURL: directoryURL,
            fileManager: fileManager,
            directoryDurabilityBoundaryURL: applicationSupportURL
        )
    }

    init(
        directoryURL: URL,
        fileManager: FileManager = .default,
        directoryDurabilityBoundaryURL: URL? = nil
    ) {
        self.directoryURL = directoryURL
        self.directoryDurabilityBoundaryURL =
            directoryDurabilityBoundaryURL
                ?? directoryURL.deletingLastPathComponent()
        self.fileManager = fileManager
        encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        decoder = PropertyListDecoder()
    }

    func load() throws -> [WorkspaceMutationOperationRecoveryRecord] {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: directoryURL.path, isDirectory: &isDirectory) else {
            return []
        }
        guard isDirectory.boolValue else {
            throw CocoaError(
                .fileReadInvalidFileName,
                userInfo: [NSFilePathErrorKey: directoryURL.path]
            )
        }

        let recordURLs = try fileManager.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        )
        var records: [WorkspaceMutationOperationRecoveryRecord] = []
        for recordURL in recordURLs.sorted(by: Self.fileURLSort)
            where recordURL.pathExtension == "plist"
        {
            do {
                let values = try recordURL.resourceValues(
                    forKeys: [.isRegularFileKey, .isSymbolicLinkKey]
                )
                guard values.isRegularFile == true, values.isSymbolicLink != true,
                      let filenameID = Self.recordID(for: recordURL)
                else {
                    throw CocoaError(
                        .fileReadCorruptFile,
                        userInfo: [NSFilePathErrorKey: recordURL.path]
                    )
                }
                let record = try decoder.decode(
                    WorkspaceMutationOperationRecoveryRecord.self,
                    from: Data(contentsOf: recordURL)
                )
                guard record.id == filenameID else {
                    throw CocoaError(
                        .fileReadCorruptFile,
                        userInfo: [NSFilePathErrorKey: recordURL.path]
                    )
                }
                records.append(record)
            } catch {
                // Preserve the malformed record untouched, but surface the load failure so
                // startup remains recovery-first and does not auto-open another document.
                throw error
            }
        }
        return records.sorted(by: Self.recordSort)
    }

    func upsert(_ record: WorkspaceMutationOperationRecoveryRecord) throws {
        try ensureRecoveryDirectory()
        let destination = recordURL(for: record.id)
        try WorkspaceMutationRecoveryDurableFileStore.write(
            encoder.encode(record),
            to: destination,
            directoryURL: directoryURL
        )
    }

    func remove(id: UUID) throws {
        try WorkspaceMutationRecoveryDurableFileStore.remove(
            recordURL(for: id),
            directoryURL: directoryURL
        )
    }

    func quarantineAfterLoadFailure() throws {
        try WorkspaceMutationRecoveryDurableFileStore.quarantineRecoveryDirectory(
            directoryURL
        )
        didDurablyEnsureRecoveryDirectory = false
    }

    static func recordFilename(for id: UUID) -> String {
        "\(id.uuidString.lowercased()).plist"
    }

    private func ensureRecoveryDirectory() throws {
        try WorkspaceMutationRecoveryDurableFileStore.ensureDirectoryHierarchy(
            directoryURL,
            existingHierarchyDurabilityBoundaryURL:
            directoryDurabilityBoundaryURL,
            synchronizeExistingHierarchy:
            !didDurablyEnsureRecoveryDirectory
        )
        didDurablyEnsureRecoveryDirectory = true
    }

    private func recordURL(for id: UUID) -> URL {
        directoryURL.appendingPathComponent(Self.recordFilename(for: id), isDirectory: false)
    }

    private static func recordID(for url: URL) -> UUID? {
        UUID(uuidString: url.deletingPathExtension().lastPathComponent)
    }

    private static func fileURLSort(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.lastPathComponent.utf8.lexicographicallyPrecedes(rhs.lastPathComponent.utf8)
    }

    private static func recordSort(
        _ lhs: WorkspaceMutationOperationRecoveryRecord,
        _ rhs: WorkspaceMutationOperationRecoveryRecord
    ) -> Bool {
        if lhs.updatedAt != rhs.updatedAt {
            return lhs.updatedAt < rhs.updatedAt
        }
        return lhs.id.uuidString.utf8.lexicographicallyPrecedes(rhs.id.uuidString.utf8)
    }
}
