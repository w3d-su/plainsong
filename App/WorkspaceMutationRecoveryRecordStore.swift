import Foundation

protocol WorkspaceMutationRecoveryRecord: Codable, Identifiable where ID == UUID {
    static var recoveryDirectoryName: String { get }
    var updatedAt: Date { get }
}

final class WorkspaceMutationRecoveryRecordStore<Record: WorkspaceMutationRecoveryRecord> {
    static var applicationSupportDirectoryName: String {
        "Plainsong"
    }

    static var recoveryDirectoryName: String {
        Record.recoveryDirectoryName
    }

    private let directoryURL: URL
    private let durabilityBoundary: URL
    private let fileManager: FileManager
    private let encoder = PropertyListEncoder()
    private let decoder = PropertyListDecoder()
    private var didDurablyEnsureRecoveryDirectory = false

    convenience init(fileManager: FileManager = .default) {
        let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ??
            fileManager.homeDirectoryForCurrentUser.appendingPathComponent(
                "Library/Application Support",
                isDirectory: true
            )
        let directory = support.appendingPathComponent(Self.applicationSupportDirectoryName, isDirectory: true)
            .appendingPathComponent(Self.recoveryDirectoryName, isDirectory: true)
        self.init(directoryURL: directory, fileManager: fileManager, directoryDurabilityBoundaryURL: support)
    }

    init(directoryURL: URL, fileManager: FileManager = .default, directoryDurabilityBoundaryURL: URL? = nil) {
        self.directoryURL = directoryURL
        durabilityBoundary = directoryDurabilityBoundaryURL ?? directoryURL.deletingLastPathComponent()
        self.fileManager = fileManager
        encoder.outputFormat = .binary
    }

    func load() throws -> [Record] {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: directoryURL.path, isDirectory: &isDirectory) else { return [] }
        guard isDirectory.boolValue else {
            throw CocoaError(.fileReadInvalidFileName, userInfo: [NSFilePathErrorKey: directoryURL.path])
        }

        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        let urls = try fileManager.contentsOfDirectory(at: directoryURL, includingPropertiesForKeys: Array(keys),
                                                       options: .skipsHiddenFiles)
        let records = try urls.filter { $0.pathExtension.caseInsensitiveCompare("plist") == .orderedSame }
            .sorted { $0.lastPathComponent.utf8.lexicographicallyPrecedes($1.lastPathComponent.utf8) }
            .map { url in
                let values = try url.resourceValues(forKeys: keys)
                // Accept only the name that `upsert`, `remove` and `quarantine` address. On a
                // case-sensitive volume they would leave behind or duplicate any other spelling
                // of the UUID. One accepted name per ID also keeps loaded IDs unique.
                guard values.isRegularFile == true, values.isSymbolicLink != true,
                      let filenameID = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
                      url.lastPathComponent == Self.recordFilename(for: filenameID)
                else {
                    throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: url.path])
                }
                let record = try decoder.decode(Record.self, from: Data(contentsOf: url))
                guard record.id == filenameID else {
                    throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: url.path])
                }
                return record
            }
        return records.sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt < rhs.updatedAt }
            return lhs.id.uuidString.utf8.lexicographicallyPrecedes(rhs.id.uuidString.utf8)
        }
    }

    func upsert(_ record: Record) throws {
        try WorkspaceMutationRecoveryDurableFileStore.ensureDirectoryHierarchy(
            directoryURL, existingHierarchyDurabilityBoundaryURL: durabilityBoundary,
            synchronizeExistingHierarchy: !didDurablyEnsureRecoveryDirectory
        )
        didDurablyEnsureRecoveryDirectory = true
        try WorkspaceMutationRecoveryDurableFileStore.write(
            encoder.encode(record), to: recordURL(for: record.id), directoryURL: directoryURL
        )
    }

    func remove(id: UUID) throws {
        try WorkspaceMutationRecoveryDurableFileStore.remove(recordURL(for: id), directoryURL: directoryURL)
    }

    func quarantineAfterLoadFailure() throws {
        try WorkspaceMutationRecoveryDurableFileStore.quarantineRecoveryDirectory(directoryURL)
        didDurablyEnsureRecoveryDirectory = false
    }

    static func recordFilename(for id: UUID) -> String {
        "\(id.uuidString.lowercased()).plist"
    }

    private func recordURL(for id: UUID) -> URL {
        directoryURL.appendingPathComponent(Self.recordFilename(for: id), isDirectory: false)
    }
}

extension WorkspaceMutationRecoveryRecordStore where Record == WorkspaceMutationTextRecoveryRecord {
    func quarantine(id: UUID) throws {
        let filename = "\(Self.recordFilename(for: id))-stop-tracking-\(UUID().uuidString.lowercased()).quarantine"
        try WorkspaceMutationRecoveryDurableFileStore.quarantineRecord(
            recordURL(for: id), as: filename, directoryURL: directoryURL
        )
    }
}
