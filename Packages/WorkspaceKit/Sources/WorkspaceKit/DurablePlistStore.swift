import Darwin
import Foundation

/// Record persisted as `<lowercase-uuid>.plist` inside a `DurablePlistStore`.
public protocol DurablePlistRecord: Codable, Sendable, Identifiable where ID == UUID {}

/// Generic atomic durable `.plist` record store with lowercase-UUID exact-case validation via
/// `ATTR_CMN_NAME`, `O_NOFOLLOW`, `EINTR`-safe write + `fsync`, directory durability, and
/// quarantine support preserving corrupt files for review.
public final class DurablePlistStore<Record: DurablePlistRecord>: @unchecked Sendable {
    public enum Event: Equatable, Sendable {
        case directoryCreated(URL)
        case directorySynchronized(URL)
    }

    public typealias EventHandler = @Sendable (Event) -> Void
    public typealias DescriptorSynchronizer = @Sendable (Int32) -> Int32

    public static func defaultSynchronizeDescriptor(_ fd: Int32) -> Int32 {
        DarwinFS.syncDescriptor(fd)
    }

    public let directoryURL: URL
    private let durabilityBoundaryURL: URL
    private let lock = NSLock()
    private var didDurablyEnsureDirectory = false

    public init(directoryURL: URL, directoryDurabilityBoundaryURL: URL? = nil) {
        self.directoryURL = directoryURL
        durabilityBoundaryURL = directoryDurabilityBoundaryURL ?? directoryURL.deletingLastPathComponent()
    }

    public static func recordFilename(for id: UUID) -> String {
        "\(id.uuidString.lowercased()).plist"
    }

    /// Loads every `<lowercase-uuid>.plist` record in `directoryURL` without following symlinks,
    /// validating exact on-disk casing via `ATTR_CMN_NAME`. Corrupt files are never modified.
    public func loadAll() throws -> [Record] {
        guard let dirFD = try openExistingDirectoryForRead() else { return [] }
        let names = try listPlistFilenames(in: dirFD.rawValue)
            .sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        let decoder = PropertyListDecoder()
        var records: [Record] = []
        records.reserveCapacity(names.count)
        var seenIDs = Set<UUID>()
        for name in names {
            let record = try loadSingleRecord(named: name, in: dirFD.rawValue, decoder: decoder, seenIDs: &seenIDs)
            records.append(record)
        }
        return records
    }

    /// Durably writes `record` as binary `.plist` via `O_CREAT | O_EXCL` temp file, `EINTR`-safe
    /// `write` + `fsync`, atomic `renameat`, and parent directory `fsync`.
    public func upsert(
        _ record: Record,
        eventHandler: EventHandler? = nil,
        descriptorSynchronizer: DescriptorSynchronizer = DurablePlistStore.defaultSynchronizeDescriptor
    ) throws {
        let shouldSyncExisting = lock.withLock { !didDurablyEnsureDirectory }
        try Self.ensureDirectoryHierarchy(
            directoryURL,
            existingHierarchyDurabilityBoundaryURL: durabilityBoundaryURL,
            synchronizeExistingHierarchy: shouldSyncExisting,
            eventHandler: eventHandler,
            descriptorSynchronizer: descriptorSynchronizer
        )
        lock.withLock { didDurablyEnsureDirectory = true }

        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(record)
        try writeAtomically(
            data,
            filename: Self.recordFilename(for: record.id),
            eventHandler: eventHandler,
            descriptorSynchronizer: descriptorSynchronizer
        )
    }

    /// Removes the record for `id` (succeeding if already absent) and `fsync`s the directory.
    public func remove(
        id: UUID,
        eventHandler: EventHandler? = nil,
        descriptorSynchronizer: DescriptorSynchronizer = DurablePlistStore.defaultSynchronizeDescriptor
    ) throws {
        let dirFD = try openDirectoryForMutation()
        let filename = Self.recordFilename(for: id)
        if filename.withCStringPreservingErrno({ Darwin.unlinkat(dirFD.rawValue, $0, 0) }) != 0, errno != ENOENT {
            throw Self.makePOSIXError(errno)
        }
        try Self.synchronizeDescriptor(
            dirFD.rawValue, directoryURL: directoryURL,
            eventHandler: eventHandler, descriptorSynchronizer: descriptorSynchronizer
        )
    }

    /// Atomically renames a single record file aside with `RENAME_EXCL | RENAME_NOFOLLOW_ANY`.
    public func quarantineRecord(
        id: UUID,
        as quarantineFilename: String,
        eventHandler: EventHandler? = nil,
        descriptorSynchronizer: DescriptorSynchronizer = DurablePlistStore.defaultSynchronizeDescriptor
    ) throws {
        let dirFD = try openDirectoryForMutation()
        let sourceName = Self.recordFilename(for: id)
        let renamed = sourceName.withCStringPreservingErrno { src in
            quarantineFilename.withCStringPreservingErrno { dst in
                Darwin.renameatx_np(dirFD.rawValue, src, dirFD.rawValue, dst, UInt32(RENAME_EXCL | RENAME_NOFOLLOW_ANY))
            }
        }
        guard renamed == 0 else { throw Self.makePOSIXError(errno) }
        try Self.synchronizeDescriptor(
            dirFD.rawValue, directoryURL: directoryURL,
            eventHandler: eventHandler, descriptorSynchronizer: descriptorSynchronizer
        )
    }

    /// Atomically renames the entire corrupt recovery directory aside for user review.
    @discardableResult
    public func quarantineDirectory(
        eventHandler: EventHandler? = nil,
        descriptorSynchronizer: DescriptorSynchronizer = DurablePlistStore.defaultSynchronizeDescriptor
    ) throws -> URL? {
        let parentURL = directoryURL.deletingLastPathComponent()
        let parentFD = try Self.openDirectoryFD(parentURL, noFollow: false)
        let sourceName = directoryURL.lastPathComponent

        for _ in 0 ..< 32 {
            let quarantineName = "\(sourceName)-unreadable-\(UUID().uuidString.lowercased())"
            let renamed = sourceName.withCStringPreservingErrno { src in
                quarantineName.withCStringPreservingErrno { dst in
                    Darwin.renameatx_np(
                        parentFD.rawValue, src, parentFD.rawValue, dst,
                        UInt32(RENAME_EXCL | RENAME_NOFOLLOW_ANY)
                    )
                }
            }
            if renamed == 0 {
                try Self.synchronizeDescriptor(
                    parentFD.rawValue, directoryURL: parentURL,
                    eventHandler: eventHandler, descriptorSynchronizer: descriptorSynchronizer
                )
                lock.withLock { didDurablyEnsureDirectory = false }
                return parentURL.appendingPathComponent(quarantineName, isDirectory: true)
            }
            if errno == ENOENT {
                try Self.synchronizeDescriptor(
                    parentFD.rawValue, directoryURL: parentURL,
                    eventHandler: eventHandler, descriptorSynchronizer: descriptorSynchronizer
                )
                lock.withLock { didDurablyEnsureDirectory = false }
                return nil
            }
            guard errno == EEXIST else { throw Self.makePOSIXError(errno) }
        }
        throw POSIXError(.EEXIST)
    }

    public static func ensureDirectoryHierarchy(
        _ directoryURL: URL,
        existingHierarchyDurabilityBoundaryURL: URL? = nil,
        synchronizeExistingHierarchy: Bool = true,
        eventHandler: EventHandler? = nil,
        descriptorSynchronizer: DescriptorSynchronizer = DurablePlistStore.defaultSynchronizeDescriptor
    ) throws {
        var missing: [URL] = []
        var cursor = directoryURL
        while !directoryExists(cursor) {
            guard errno == ENOENT else { throw makePOSIXError(errno) }
            missing.append(cursor)
            let parent = cursor.deletingLastPathComponent()
            guard parent != cursor else { throw POSIXError(.ENOENT) }
            cursor = parent
        }
        for dir in missing.reversed() {
            let created = try createDirectoryIfMissing(dir)
            if created || dir == directoryURL { try setDirectoryPermissions(dir, permissions: mode_t(0o700)) }
            if created { eventHandler?(.directoryCreated(dir)) }
            try synchronizeDirectory(dir, eventHandler: eventHandler, descriptorSynchronizer: descriptorSynchronizer)
            try synchronizeDirectory(
                dir.deletingLastPathComponent(),
                eventHandler: eventHandler,
                descriptorSynchronizer: descriptorSynchronizer
            )
        }
        try requireDirectory(directoryURL)
        if missing.isEmpty { try setDirectoryPermissions(directoryURL, permissions: mode_t(0o700)) }
        if synchronizeExistingHierarchy || !missing.isEmpty {
            for existing in try hierarchyChain(from: directoryURL, through: existingHierarchyDurabilityBoundaryURL) {
                try synchronizeDirectory(
                    existing, eventHandler: eventHandler, descriptorSynchronizer: descriptorSynchronizer
                )
            }
        }
    }
}

private extension DurablePlistStore {
    func openExistingDirectoryForRead() throws -> OwnedFD? {
        var dirStatus = stat()
        let result = directoryURL.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { errno = EINVAL; return -1 }
            return Darwin.lstat(path, &dirStatus)
        }
        if result != 0 {
            if errno == ENOENT { return nil }
            throw Self.makePOSIXError(errno)
        }
        guard (dirStatus.st_mode & S_IFMT) == S_IFDIR else {
            throw CocoaError(.fileReadInvalidFileName, userInfo: [NSFilePathErrorKey: directoryURL.path])
        }
        return try Self.openDirectoryFD(directoryURL, noFollow: true)
    }

    func loadSingleRecord(
        named name: String,
        in dirFD: Int32,
        decoder: PropertyListDecoder,
        seenIDs: inout Set<UUID>
    ) throws -> Record {
        let fileURL = directoryURL.appendingPathComponent(name, isDirectory: false)
        guard let storedBytes = try DarwinFS.storedEntryName(parentDescriptor: dirFD, leaf: name),
              let storedName = String(bytes: storedBytes, encoding: .utf8),
              let filenameID = UUID(uuidString: (storedName as NSString).deletingPathExtension),
              storedBytes.elementsEqual(Self.recordFilename(for: filenameID).utf8),
              seenIDs.insert(filenameID).inserted
        else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: fileURL.path])
        }
        let raw = storedName.withCStringPreservingErrno {
            Darwin.openat(dirFD, $0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }
        guard let fileFD = OwnedFD(taking: raw) else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: fileURL.path])
        }
        var status = stat()
        guard Darwin.fstat(fileFD.rawValue, &status) == 0, DarwinFS.isRegularFile(status) else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: fileURL.path])
        }
        let data = try DarwinFS.readAllBytes(
            descriptor: fileFD.rawValue,
            maximumByteCount: nil,
            hintCapacity: Int(status.st_size)
        )
        let record: Record
        do {
            record = try decoder.decode(Record.self, from: data)
        } catch {
            throw CocoaError(
                .fileReadCorruptFile,
                userInfo: [NSFilePathErrorKey: fileURL.path, NSUnderlyingErrorKey: error]
            )
        }
        guard record.id == filenameID else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: fileURL.path])
        }
        return record
    }

    func writeAtomically(
        _ data: Data,
        filename: String,
        eventHandler: EventHandler?,
        descriptorSynchronizer: DescriptorSynchronizer
    ) throws {
        let dirFD = try openDirectoryForMutation()
        let tempName = ".\(filename).\(UUID().uuidString.lowercased()).tmp"
        let raw = tempName.withCStringPreservingErrno {
            Darwin.openat(dirFD.rawValue, $0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        }
        guard let tempFD = OwnedFD(taking: raw) else { throw Self.makePOSIXError(errno) }
        var shouldUnlink = true
        defer {
            if shouldUnlink { _ = tempName.withCStringPreservingErrno { Darwin.unlinkat(dirFD.rawValue, $0, 0) } }
        }
        try DarwinFS.writeAllBytes(data, descriptor: tempFD.rawValue)
        guard descriptorSynchronizer(tempFD.rawValue) == 0 else { throw Self.makePOSIXError(errno) }
        let renamed = tempName.withCStringPreservingErrno { src in
            filename.withCStringPreservingErrno { dst in
                Darwin.renameat(dirFD.rawValue, src, dirFD.rawValue, dst)
            }
        }
        guard renamed == 0 else { throw Self.makePOSIXError(errno) }
        shouldUnlink = false
        try Self.synchronizeDescriptor(
            dirFD.rawValue, directoryURL: directoryURL,
            eventHandler: eventHandler, descriptorSynchronizer: descriptorSynchronizer
        )
    }

    func openDirectoryForMutation() throws -> OwnedFD {
        try Self.openDirectoryFD(directoryURL, noFollow: true)
    }

    func listPlistFilenames(in dirFD: Int32) throws -> [String] {
        let dupFD = Darwin.fcntl(dirFD, F_DUPFD_CLOEXEC, 0)
        guard dupFD >= 0, let dir = Darwin.fdopendir(dupFD) else {
            if dupFD >= 0 { Darwin.close(dupFD) }
            throw Self.makePOSIXError(errno)
        }
        defer { Darwin.closedir(dir) }
        var names: [String] = []
        while let entry = Darwin.readdir(dir) {
            let name = withUnsafePointer(to: entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            if name.utf8.first != 0x2E,
               (name as NSString).pathExtension.caseInsensitiveCompare("plist") == .orderedSame
            {
                names.append(name)
            }
        }
        return names
    }

    static func openDirectoryFD(_ url: URL, noFollow: Bool) throws -> OwnedFD {
        let flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | (noFollow ? O_NOFOLLOW : 0)
        let raw = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { errno = EINVAL; return -1 }
            return Darwin.open(path, flags)
        }
        guard let fd = OwnedFD(taking: raw) else { throw makePOSIXError(errno) }
        return fd
    }

    static func directoryExists(_ url: URL) -> Bool {
        var status = stat()
        let result = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { errno = EINVAL; return -1 }
            return Darwin.lstat(path, &status)
        }
        guard result == 0 else { return false }
        if (status.st_mode & S_IFMT) != S_IFDIR { errno = ENOTDIR; return false }
        return true
    }

    static func requireDirectory(_ url: URL) throws {
        guard directoryExists(url) else { throw makePOSIXError(errno) }
    }

    static func createDirectoryIfMissing(_ url: URL) throws -> Bool {
        let result = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { errno = EINVAL; return -1 }
            return Darwin.mkdir(path, mode_t(0o700))
        }
        if result == 0 { return true }
        guard errno == EEXIST else { throw makePOSIXError(errno) }
        try requireDirectory(url)
        return false
    }

    static func setDirectoryPermissions(_ url: URL, permissions: mode_t) throws {
        let fd = try openDirectoryFD(url, noFollow: true)
        guard Darwin.fchmod(fd.rawValue, permissions) == 0 else { throw makePOSIXError(errno) }
    }

    static func hierarchyChain(from directoryURL: URL, through boundaryURL: URL?) throws -> [URL] {
        guard let boundaryURL else { return [directoryURL] }
        var chain: [URL] = []
        var cursor = directoryURL
        while true {
            chain.append(cursor)
            if cursor == boundaryURL { return chain }
            let parent = cursor.deletingLastPathComponent()
            guard parent != cursor else { throw POSIXError(.EINVAL) }
            cursor = parent
        }
    }

    static func synchronizeDirectory(
        _ url: URL,
        eventHandler: EventHandler?,
        descriptorSynchronizer: DescriptorSynchronizer
    ) throws {
        let fd = try openDirectoryFD(url, noFollow: true)
        try synchronizeDescriptor(
            fd.rawValue, directoryURL: url,
            eventHandler: eventHandler, descriptorSynchronizer: descriptorSynchronizer
        )
    }

    static func synchronizeDescriptor(
        _ descriptor: Int32,
        directoryURL: URL,
        eventHandler: EventHandler?,
        descriptorSynchronizer: DescriptorSynchronizer
    ) throws {
        guard descriptorSynchronizer(descriptor) == 0 else { throw makePOSIXError(errno) }
        eventHandler?(.directorySynchronized(directoryURL))
    }

    static func makePOSIXError(_ code: Int32) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
}
