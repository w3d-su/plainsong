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
    /// validating exact on-disk casing via `ATTR_CMN_NAME` so case-insensitive APFS volumes cannot
    /// smuggle mismatched or duplicate IDs. Corrupt files are never deleted or overwritten.
    public func loadAll() throws -> [Record] {
        var dirStatus = stat()
        let dirStatResult = directoryURL.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { errno = EINVAL; return -1 }
            return Darwin.lstat(path, &dirStatus)
        }
        if dirStatResult != 0 {
            if errno == ENOENT { return [] }
            throw currentPOSIXError()
        }
        guard (dirStatus.st_mode & S_IFMT) == S_IFDIR else {
            throw CocoaError(.fileReadInvalidFileName, userInfo: [NSFilePathErrorKey: directoryURL.path])
        }

        let dirRaw = directoryURL.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { errno = EINVAL; return -1 }
            return Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard let dirFD = OwnedFD(taking: dirRaw) else { throw currentPOSIXError() }

        let names = try listPlistFilenames(in: dirFD.rawValue)
            .sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        let decoder = PropertyListDecoder()
        var records: [Record] = []
        records.reserveCapacity(names.count)
        var seenIDs = Set<UUID>()

        for name in names {
            let fileURL = directoryURL.appendingPathComponent(name, isDirectory: false)
            // Verify exact on-disk case spelling via ATTR_CMN_NAME and lowercase-UUID format.
            guard let storedBytes = try DarwinFS.storedEntryName(parentDescriptor: dirFD.rawValue, leaf: name),
                  let storedName = String(bytes: storedBytes, encoding: .utf8)
            else {
                throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: fileURL.path])
            }
            let stem = (storedName as NSString).deletingPathExtension
            guard let filenameID = UUID(uuidString: stem),
                  storedBytes.elementsEqual(Self.recordFilename(for: filenameID).utf8),
                  seenIDs.insert(filenameID).inserted
            else {
                throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: fileURL.path])
            }

            let fileRaw = storedName.withCStringPreservingErrno {
                Darwin.openat(dirFD.rawValue, $0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            }
            guard let fileFD = OwnedFD(taking: fileRaw) else {
                throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: fileURL.path])
            }
            var st = stat()
            guard Darwin.fstat(fileFD.rawValue, &st) == 0, DarwinFS.isRegularFile(st) else {
                throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: fileURL.path])
            }
            let data = try DarwinFS.readAllBytes(
                descriptor: fileFD.rawValue,
                maximumByteCount: nil,
                hintCapacity: Int(st.st_size)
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
        let unlinked = filename.withCStringPreservingErrno { Darwin.unlinkat(dirFD.rawValue, $0, 0) }
        if unlinked != 0, errno != ENOENT {
            throw currentPOSIXError()
        }
        try Self.synchronizeDescriptor(
            dirFD.rawValue, directoryURL: directoryURL,
            eventHandler: eventHandler, descriptorSynchronizer: descriptorSynchronizer
        )
    }

    /// Atomically renames a single record file aside with `RENAME_EXCL | RENAME_NOFOLLOW_ANY`
    /// (preserving it for review) and `fsync`s the directory.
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
        guard renamed == 0 else { throw currentPOSIXError() }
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
        let parentRaw = parentURL.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { errno = EINVAL; return -1 }
            return Darwin.open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        }
        guard let parentFD = OwnedFD(taking: parentRaw) else { throw currentPOSIXError() }
        let sourceName = directoryURL.lastPathComponent

        for _ in 0 ..< 32 {
            let quarantineName = "\(sourceName)-unreadable-\(UUID().uuidString.lowercased())"
            let renamed = sourceName.withCStringPreservingErrno { src in
                quarantineName.withCStringPreservingErrno { dst in
                    Darwin.renameatx_np(parentFD.rawValue, src, parentFD.rawValue, dst, UInt32(RENAME_EXCL | RENAME_NOFOLLOW_ANY))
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
            guard errno == EEXIST else { throw currentPOSIXError() }
        }
        throw POSIXError(.EEXIST)
    }

    // MARK: - Durable Directory & Atomic File Primitives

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
            guard errno == ENOENT else { throw Self.makePOSIXError(errno) }
            missing.append(cursor)
            let parent = cursor.deletingLastPathComponent()
            guard parent != cursor else { throw POSIXError(.ENOENT) }
            cursor = parent
        }

        for dir in missing.reversed() {
            let created = try createDirectoryIfMissing(dir)
            if created || dir == directoryURL {
                try setDirectoryPermissions(dir, permissions: mode_t(0o700))
            }
            if created { eventHandler?(.directoryCreated(dir)) }
            try synchronizeDirectory(dir, eventHandler: eventHandler, descriptorSynchronizer: descriptorSynchronizer)
            try synchronizeDirectory(
                dir.deletingLastPathComponent(),
                eventHandler: eventHandler,
                descriptorSynchronizer: descriptorSynchronizer
            )
        }

        try requireDirectory(directoryURL)
        if missing.isEmpty {
            try setDirectoryPermissions(directoryURL, permissions: mode_t(0o700))
        }
        if synchronizeExistingHierarchy || !missing.isEmpty {
            for existing in try hierarchyChain(from: directoryURL, through: existingHierarchyDurabilityBoundaryURL) {
                try synchronizeDirectory(existing, eventHandler: eventHandler, descriptorSynchronizer: descriptorSynchronizer)
            }
        }
    }

    private func writeAtomically(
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
        guard let tempFD = OwnedFD(taking: raw) else { throw currentPOSIXError() }

        var shouldUnlink = true
        defer {
            if shouldUnlink {
                _ = tempName.withCStringPreservingErrno { Darwin.unlinkat(dirFD.rawValue, $0, 0) }
            }
        }

        try DarwinFS.writeAllBytes(data, descriptor: tempFD.rawValue)
        guard descriptorSynchronizer(tempFD.rawValue) == 0 else { throw currentPOSIXError() }

        let renamed = tempName.withCStringPreservingErrno { src in
            filename.withCStringPreservingErrno { dst in
                Darwin.renameat(dirFD.rawValue, src, dirFD.rawValue, dst)
            }
        }
        guard renamed == 0 else { throw currentPOSIXError() }
        shouldUnlink = false
        try Self.synchronizeDescriptor(
            dirFD.rawValue, directoryURL: directoryURL,
            eventHandler: eventHandler, descriptorSynchronizer: descriptorSynchronizer
        )
    }

    private func openDirectoryForMutation() throws -> OwnedFD {
        let raw = directoryURL.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { errno = EINVAL; return -1 }
            return Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard let fd = OwnedFD(taking: raw) else { throw currentPOSIXError() }
        return fd
    }

    private func listPlistFilenames(in dirFD: Int32) throws -> [String] {
        let dupFD = Darwin.fcntl(dirFD, F_DUPFD_CLOEXEC, 0)
        guard dupFD >= 0, let dir = Darwin.fdopendir(dupFD) else {
            if dupFD >= 0 { Darwin.close(dupFD) }
            throw currentPOSIXError()
        }
        defer { Darwin.closedir(dir) }
        var names: [String] = []
        while let entry = Darwin.readdir(dir) {
            let name = withUnsafePointer(to: entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            guard name.utf8.first != 0x2E else { continue }
            if (name as NSString).pathExtension.caseInsensitiveCompare("plist") == .orderedSame {
                names.append(name)
            }
        }
        return names
    }

    private static func directoryExists(_ url: URL) -> Bool {
        var st = stat()
        let res = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { errno = EINVAL; return -1 }
            return Darwin.lstat(path, &st)
        }
        guard res == 0 else { return false }
        if (st.st_mode & S_IFMT) != S_IFDIR { errno = ENOTDIR; return false }
        return true
    }

    private static func requireDirectory(_ url: URL) throws {
        var st = stat()
        let res = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { errno = EINVAL; return -1 }
            return Darwin.lstat(path, &st)
        }
        guard res == 0 else { throw makePOSIXError(errno) }
        guard (st.st_mode & S_IFMT) == S_IFDIR else { throw POSIXError(.ENOTDIR) }
    }

    private static func createDirectoryIfMissing(_ url: URL) throws -> Bool {
        let res = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { errno = EINVAL; return -1 }
            return Darwin.mkdir(path, mode_t(0o700))
        }
        if res == 0 { return true }
        guard errno == EEXIST else { throw makePOSIXError(errno) }
        try requireDirectory(url)
        return false
    }

    private static func setDirectoryPermissions(_ url: URL, permissions: mode_t) throws {
        let raw = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { errno = EINVAL; return -1 }
            return Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard let fd = OwnedFD(taking: raw) else { throw makePOSIXError(errno) }
        guard Darwin.fchmod(fd.rawValue, permissions) == 0 else { throw makePOSIXError(errno) }
    }

    private static func hierarchyChain(from directoryURL: URL, through boundaryURL: URL?) throws -> [URL] {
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

    private static func synchronizeDirectory(
        _ url: URL,
        eventHandler: EventHandler?,
        descriptorSynchronizer: DescriptorSynchronizer
    ) throws {
        let raw = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { errno = EINVAL; return -1 }
            return Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard let fd = OwnedFD(taking: raw) else { throw makePOSIXError(errno) }
        try synchronizeDescriptor(
            fd.rawValue, directoryURL: url,
            eventHandler: eventHandler, descriptorSynchronizer: descriptorSynchronizer
        )
    }

    private static func synchronizeDescriptor(
        _ descriptor: Int32,
        directoryURL: URL,
        eventHandler: EventHandler?,
        descriptorSynchronizer: DescriptorSynchronizer
    ) throws {
        guard descriptorSynchronizer(descriptor) == 0 else { throw makePOSIXError(errno) }
        eventHandler?(.directorySynchronized(directoryURL))
    }

    private func currentPOSIXError() -> POSIXError { Self.makePOSIXError(errno) }

    private static func makePOSIXError(_ code: Int32) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
}
