import Darwin
import Foundation

/// Record persisted as `<lowercase-uuid>.plist` inside a `DurablePlistStore`.
public protocol DurablePlistRecord: Codable, Sendable, Identifiable where ID == UUID {}

/// Atomic durable `.plist` record store with `ATTR_CMN_NAME` exact-case validation, `O_NOFOLLOW`,
/// `EINTR`-safe write + `fsync`, directory durability, and corrupt-file quarantine.
public final class DurablePlistStore<Record: DurablePlistRecord>: @unchecked Sendable {
    public enum Event: Equatable, Sendable {
        case directoryCreated(URL), directorySynchronized(URL)
    }

    public typealias EventHandler = @Sendable (Event) -> Void
    public typealias DescriptorSynchronizer = @Sendable (Int32) -> Int32
    public static func defaultSynchronizeDescriptor(_ fd: Int32) -> Int32 {
        DarwinFS.syncDescriptor(fd)
    }

    public static func recordFilename(for id: UUID) -> String {
        "\(id.uuidString.lowercased()).plist"
    }

    public let directoryURL: URL
    private let durabilityBoundaryURL: URL
    private let lock = NSLock()
    private var didDurablyEnsureDirectory = false

    public init(directoryURL: URL, directoryDurabilityBoundaryURL: URL? = nil) {
        self.directoryURL = directoryURL
        durabilityBoundaryURL = directoryDurabilityBoundaryURL ?? directoryURL.deletingLastPathComponent()
    }

    public func loadAll() throws -> [Record] {
        var dirStatus = stat()
        if Self.withFSPath(directoryURL, { Darwin.lstat($0, &dirStatus) }) != 0 {
            if errno == ENOENT { return [] }
            throw Self.posixError()
        }
        guard DarwinFS.isDirectory(dirStatus) else {
            throw CocoaError(.fileReadInvalidFileName, userInfo: [NSFilePathErrorKey: directoryURL.path])
        }
        let dirFD = try Self.openDirectoryFD(directoryURL, noFollow: true)
        let names = try Self.listPlistFilenames(in: dirFD.rawValue)
        let decoder = PropertyListDecoder()
        var records: [Record] = []
        records.reserveCapacity(names.count)
        var seenIDs = Set<UUID>()
        for name in names {
            try records.append(loadSingleRecord(named: name, in: dirFD.rawValue, decoder: decoder, seenIDs: &seenIDs))
        }
        return records
    }

    public func upsert(
        _ record: Record, eventHandler: EventHandler? = nil,
        descriptorSynchronizer: DescriptorSynchronizer = DurablePlistStore.defaultSynchronizeDescriptor
    ) throws {
        let shouldSync = lock.withLock { !didDurablyEnsureDirectory }
        try Self.ensureDirectoryHierarchy(
            directoryURL, existingHierarchyDurabilityBoundaryURL: durabilityBoundaryURL,
            synchronizeExistingHierarchy: shouldSync,
            eventHandler: eventHandler, descriptorSynchronizer: descriptorSynchronizer
        )
        lock.withLock { didDurablyEnsureDirectory = true }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(record)
        let dirFD = try Self.openDirectoryFD(directoryURL, noFollow: true)
        let filename = Self.recordFilename(for: record.id)
        let tempName = ".\(filename).\(UUID().uuidString.lowercased()).tmp"
        guard let tempFD = OwnedFD(taking: DarwinFS.openat(
            dirFD.rawValue, tempName, flags: O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode: 0o600
        )) else { throw Self.posixError() }
        var shouldUnlink = true
        defer { if shouldUnlink { _ = DarwinFS.unlinkat(dirFD.rawValue, tempName) } }
        try DarwinFS.writeAllBytes(data, descriptor: tempFD.rawValue)
        guard descriptorSynchronizer(tempFD.rawValue) == 0 else { throw Self.posixError() }
        let renamed = tempName.withCStringPreservingErrno { src in
            filename.withCStringPreservingErrno { dst in Darwin.renameat(dirFD.rawValue, src, dirFD.rawValue, dst) }
        }
        guard renamed == 0 else { throw Self.posixError() }
        shouldUnlink = false
        try Self.syncFD(dirFD.rawValue, url: directoryURL, eventHandler: eventHandler, sync: descriptorSynchronizer)
    }

    public func remove(
        id: UUID, eventHandler: EventHandler? = nil,
        descriptorSynchronizer: DescriptorSynchronizer = DurablePlistStore.defaultSynchronizeDescriptor
    ) throws {
        let dirFD = try Self.openDirectoryFD(directoryURL, noFollow: true)
        if DarwinFS.unlinkat(dirFD.rawValue, Self.recordFilename(for: id)) != 0,
           errno != ENOENT { throw Self.posixError() }
        try Self.syncFD(dirFD.rawValue, url: directoryURL, eventHandler: eventHandler, sync: descriptorSynchronizer)
    }

    public func quarantineRecord(
        id: UUID, as quarantineFilename: String, eventHandler: EventHandler? = nil,
        descriptorSynchronizer: DescriptorSynchronizer = DurablePlistStore.defaultSynchronizeDescriptor
    ) throws {
        let dirFD = try Self.openDirectoryFD(directoryURL, noFollow: true)
        guard DarwinFS.renameNoFollow(
            from: dirFD.rawValue, Self.recordFilename(for: id),
            to: dirFD.rawValue, quarantineFilename, flags: UInt32(RENAME_EXCL)
        ) == 0 else { throw Self.posixError() }
        try Self.syncFD(dirFD.rawValue, url: directoryURL, eventHandler: eventHandler, sync: descriptorSynchronizer)
    }

    @discardableResult
    public func quarantineDirectory(
        eventHandler: EventHandler? = nil,
        descriptorSynchronizer: DescriptorSynchronizer = DurablePlistStore.defaultSynchronizeDescriptor
    ) throws -> URL? {
        let parentURL = directoryURL.deletingLastPathComponent()
        let parentFD = try Self.openDirectoryFD(parentURL, noFollow: false)
        let sourceName = directoryURL.lastPathComponent
        for _ in 0 ..< 32 {
            let qName = "\(sourceName)-unreadable-\(UUID().uuidString.lowercased())"
            let renamed = DarwinFS.renameNoFollow(
                from: parentFD.rawValue, sourceName, to: parentFD.rawValue, qName, flags: UInt32(RENAME_EXCL)
            )
            if renamed == 0 || errno == ENOENT {
                try Self.syncFD(
                    parentFD.rawValue,
                    url: parentURL,
                    eventHandler: eventHandler,
                    sync: descriptorSynchronizer
                )
                lock.withLock { didDurablyEnsureDirectory = false }
                return renamed == 0 ? parentURL.appendingPathComponent(qName, isDirectory: true) : nil
            }
            guard errno == EEXIST else { throw Self.posixError() }
        }
        throw POSIXError(.EEXIST)
    }

    public static func ensureDirectoryHierarchy(
        _ directoryURL: URL, existingHierarchyDurabilityBoundaryURL: URL? = nil,
        synchronizeExistingHierarchy: Bool = true, eventHandler: EventHandler? = nil,
        descriptorSynchronizer: DescriptorSynchronizer = DurablePlistStore.defaultSynchronizeDescriptor
    ) throws {
        let missing = try missingAncestors(of: directoryURL)
        for dir in missing.reversed() {
            let created = try createDirectoryIfMissing(dir)
            if created || dir == directoryURL { try chmodDirectory700(dir) }
            if created { eventHandler?(.directoryCreated(dir)) }
            try syncDir(dir, eventHandler: eventHandler, sync: descriptorSynchronizer)
            try syncDir(dir.deletingLastPathComponent(), eventHandler: eventHandler, sync: descriptorSynchronizer)
        }
        guard directoryExists(directoryURL) else { throw posixError() }
        if missing.isEmpty { try chmodDirectory700(directoryURL) }
        if synchronizeExistingHierarchy || !missing.isEmpty {
            for existing in try hierarchyChain(from: directoryURL, through: existingHierarchyDurabilityBoundaryURL) {
                try syncDir(existing, eventHandler: eventHandler, sync: descriptorSynchronizer)
            }
        }
    }
}

private extension DurablePlistStore {
    func loadSingleRecord(
        named name: String, in dirFD: Int32, decoder: PropertyListDecoder, seenIDs: inout Set<UUID>
    ) throws -> Record {
        let fileURL = directoryURL.appendingPathComponent(name, isDirectory: false)
        func corrupt(_ underlying: Error? = nil) -> CocoaError {
            var info: [String: Any] = [NSFilePathErrorKey: fileURL.path]
            if let underlying { info[NSUnderlyingErrorKey] = underlying }
            return CocoaError(.fileReadCorruptFile, userInfo: info)
        }
        guard let storedBytes = try DarwinFS.storedEntryName(parentDescriptor: dirFD, leaf: name),
              let storedName = String(bytes: storedBytes, encoding: .utf8),
              let filenameID = UUID(uuidString: (storedName as NSString).deletingPathExtension),
              storedBytes.elementsEqual(Self.recordFilename(for: filenameID).utf8),
              seenIDs.insert(filenameID).inserted,
              let fileFD = OwnedFD(taking: DarwinFS.openat(
                  dirFD,
                  storedName,
                  flags: O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
              )),
              let st = DarwinFS.fstat(fileFD.rawValue), DarwinFS.isRegularFile(st)
        else { throw corrupt() }
        let data = try DarwinFS.readAllBytes(
            descriptor: fileFD.rawValue,
            maximumByteCount: nil,
            hintCapacity: Int(st.st_size)
        )
        let record: Record
        do { record = try decoder.decode(Record.self, from: data) } catch { throw corrupt(error) }
        guard record.id == filenameID else { throw corrupt() }
        return record
    }

    static func listPlistFilenames(in dirFD: Int32) throws -> [String] {
        try DarwinFS.withDirectoryStream(dirFD) { dir in
            var result: [String] = []
            while let entry = Darwin.readdir(dir) {
                let name = withUnsafePointer(to: entry.pointee.d_name) {
                    $0
                        .withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) {
                            String(cString: $0)
                        }
                }
                if name.utf8.first != 0x2E,
                   (name as NSString).pathExtension.caseInsensitiveCompare("plist") == .orderedSame
                {
                    result.append(name)
                }
            }
            return result.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        }
    }

    static func missingAncestors(of directoryURL: URL) throws -> [URL] {
        var missing: [URL] = []
        var cursor = directoryURL
        while !directoryExists(cursor) {
            guard errno == ENOENT else { throw posixError() }
            missing.append(cursor)
            let parent = cursor.deletingLastPathComponent()
            guard parent != cursor else { throw POSIXError(.ENOENT) }
            cursor = parent
        }
        return missing
    }

    static func withFSPath(_ url: URL, _ body: (UnsafePointer<CChar>) -> Int32) -> Int32 {
        url.withUnsafeFileSystemRepresentation { ptr in
            guard let ptr else { errno = EINVAL; return -1 }
            return body(ptr)
        }
    }

    static func openDirectoryFD(_ url: URL, noFollow: Bool) throws -> OwnedFD {
        let flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | (noFollow ? O_NOFOLLOW : 0)
        guard let fd = OwnedFD(taking: withFSPath(url) { Darwin.open($0, flags) }) else { throw posixError() }
        return fd
    }

    static func chmodDirectory700(_ url: URL) throws {
        let fd = try openDirectoryFD(url, noFollow: true)
        guard Darwin.fchmod(fd.rawValue, 0o700) == 0 else { throw posixError() }
    }

    static func directoryExists(_ url: URL) -> Bool {
        var st = stat()
        guard withFSPath(url, { Darwin.lstat($0, &st) }) == 0 else { return false }
        if !DarwinFS.isDirectory(st) { errno = ENOTDIR; return false }
        return true
    }

    static func createDirectoryIfMissing(_ url: URL) throws -> Bool {
        if withFSPath(url, { Darwin.mkdir($0, 0o700) }) == 0 { return true }
        guard errno == EEXIST, directoryExists(url) else { throw posixError() }
        return false
    }

    static func hierarchyChain(from dirURL: URL, through boundaryURL: URL?) throws -> [URL] {
        guard let boundaryURL else { return [dirURL] }
        var chain: [URL] = []
        var cursor = dirURL
        while true {
            chain.append(cursor)
            if cursor == boundaryURL { return chain }
            let parent = cursor.deletingLastPathComponent()
            guard parent != cursor else { throw POSIXError(.EINVAL) }
            cursor = parent
        }
    }

    static func syncDir(_ url: URL, eventHandler: EventHandler?, sync: DescriptorSynchronizer) throws {
        let fd = try openDirectoryFD(url, noFollow: true)
        try syncFD(fd.rawValue, url: url, eventHandler: eventHandler, sync: sync)
    }

    static func syncFD(_ fd: Int32, url: URL, eventHandler: EventHandler?, sync: DescriptorSynchronizer) throws {
        guard sync(fd) == 0 else { throw posixError() }
        eventHandler?(.directorySynchronized(url))
    }

    static func posixError(_ code: Int32 = errno) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
}
