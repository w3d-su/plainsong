import Darwin
import Foundation

/// Record persisted as `<lowercase-uuid>.plist` inside a `DurablePlistStore`.
public protocol DurablePlistRecord: Codable, Sendable, Identifiable where ID == UUID {}

/// Atomic durable `.plist` record store with `ATTR_CMN_NAME` exact-case validation, `O_NOFOLLOW`,
/// `EINTR`-safe write + `fsync`, directory durability, and corrupt-file quarantine.
public final class DurablePlistStore<Record: DurablePlistRecord>: @unchecked Sendable {
    public enum Event: Equatable, Sendable { case directoryCreated(URL), directorySynchronized(URL) }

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
        var st = stat()
        if Self.withFSPath(directoryURL, { Darwin.lstat($0, &st) }) != 0 {
            if errno == ENOENT { return [] }
            throw DarwinFS.posixError()
        }
        guard DarwinFS.isDirectory(st) else {
            throw CocoaError(.fileReadInvalidFileName, userInfo: [NSFilePathErrorKey: directoryURL.path])
        }
        let dirFD = try Self.openDirFD(directoryURL, noFollow: true)
        var names: [String] = []
        try DarwinFS.directoryEntries(dirFD.rawValue) { name in
            if name.utf8.first != 0x2E,
               (name as NSString).pathExtension.caseInsensitiveCompare("plist") == .orderedSame
            {
                names.append(name)
            }
            return true
        }
        names.sort { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        let decoder = PropertyListDecoder()
        var seen = Set<UUID>()
        return try names.map { try loadSingleRecord($0, in: dirFD.rawValue, decoder: decoder, seen: &seen) }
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
        let dirFD = try Self.openDirFD(directoryURL, noFollow: true)
        let filename = Self.recordFilename(for: record.id)
        let tempName = ".\(filename).\(UUID().uuidString.lowercased()).tmp"
        guard let tempFD = OwnedFD(taking: DarwinFS.openat(
            dirFD.rawValue, tempName, flags: O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode: 0o600
        )) else { throw DarwinFS.posixError() }
        var shouldUnlink = true
        defer { if shouldUnlink { _ = DarwinFS.unlinkat(dirFD.rawValue, tempName) } }
        // A recovery record must reach the disk even when the task that asked for it is cancelled, and the
        // alert for a failed write shows the system's reason, such as a full disk.
        guard DarwinFS.writeAllBytesRaw(data, descriptor: tempFD.rawValue) == 0 else { throw DarwinFS.posixError() }
        guard descriptorSynchronizer(tempFD.rawValue) == 0 else { throw DarwinFS.posixError() }
        let renamed = tempName.withCStringPreservingErrno { src in
            filename.withCStringPreservingErrno { dst in Darwin.renameat(dirFD.rawValue, src, dirFD.rawValue, dst) }
        }
        guard renamed == 0 else { throw DarwinFS.posixError() }
        shouldUnlink = false
        try Self.syncFD(dirFD.rawValue, directoryURL, eventHandler, descriptorSynchronizer)
    }

    public func remove(
        id: UUID, eventHandler: EventHandler? = nil,
        descriptorSynchronizer: DescriptorSynchronizer = DurablePlistStore.defaultSynchronizeDescriptor
    ) throws {
        let dirFD = try Self.openDirFD(directoryURL, noFollow: true)
        if DarwinFS.unlinkat(dirFD.rawValue, Self.recordFilename(for: id)) != 0,
           errno != ENOENT { throw DarwinFS.posixError() }
        try Self.syncFD(dirFD.rawValue, directoryURL, eventHandler, descriptorSynchronizer)
    }

    public func quarantineRecord(
        id: UUID, as quarantineFilename: String, eventHandler: EventHandler? = nil,
        descriptorSynchronizer: DescriptorSynchronizer = DurablePlistStore.defaultSynchronizeDescriptor
    ) throws {
        let dirFD = try Self.openDirFD(directoryURL, noFollow: true)
        guard DarwinFS.renameNoFollow(
            from: dirFD.rawValue, Self.recordFilename(for: id),
            to: dirFD.rawValue, quarantineFilename, flags: UInt32(RENAME_EXCL)
        ) == 0 else { throw DarwinFS.posixError() }
        try Self.syncFD(dirFD.rawValue, directoryURL, eventHandler, descriptorSynchronizer)
    }

    @discardableResult
    public func quarantineDirectory(
        eventHandler: EventHandler? = nil,
        descriptorSynchronizer: DescriptorSynchronizer = DurablePlistStore.defaultSynchronizeDescriptor
    ) throws -> URL? {
        let parentURL = directoryURL.deletingLastPathComponent()
        let parentFD = try Self.openDirFD(parentURL, noFollow: false)
        let sourceName = directoryURL.lastPathComponent
        for _ in 0 ..< 32 {
            let qName = "\(sourceName)-unreadable-\(UUID().uuidString.lowercased())"
            let res = DarwinFS.renameNoFollow(
                from: parentFD.rawValue,
                sourceName,
                to: parentFD.rawValue,
                qName,
                flags: UInt32(RENAME_EXCL)
            )
            if res == 0 || errno == ENOENT {
                try Self.syncFD(parentFD.rawValue, parentURL, eventHandler, descriptorSynchronizer)
                lock.withLock { didDurablyEnsureDirectory = false }
                return res == 0 ? parentURL.appendingPathComponent(qName, isDirectory: true) : nil
            }
            guard errno == EEXIST else { throw DarwinFS.posixError() }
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
            let created = try createDirIfMissing(dir)
            if created || dir == directoryURL { try chmod700(dir) }
            if created { eventHandler?(.directoryCreated(dir)) }
            try syncDir(dir, eventHandler, descriptorSynchronizer)
            try syncDir(dir.deletingLastPathComponent(), eventHandler, descriptorSynchronizer)
        }
        guard dirExists(directoryURL) else { throw DarwinFS.posixError() }
        if missing.isEmpty { try chmod700(directoryURL) }
        if synchronizeExistingHierarchy || !missing.isEmpty {
            for existing in try hierarchyChain(from: directoryURL, through: existingHierarchyDurabilityBoundaryURL) {
                try syncDir(existing, eventHandler, descriptorSynchronizer)
            }
        }
    }
}

private extension DurablePlistStore {
    func loadSingleRecord(_ name: String, in dirFD: Int32, decoder: PropertyListDecoder,
                          seen: inout Set<UUID>) throws -> Record
    {
        let fileURL = directoryURL.appendingPathComponent(name, isDirectory: false)
        func corrupt(_ err: Error? = nil) -> CocoaError {
            var info: [String: Any] = [NSFilePathErrorKey: fileURL.path]
            if let err { info[NSUnderlyingErrorKey] = err }
            return CocoaError(.fileReadCorruptFile, userInfo: info)
        }
        guard let stored = try DarwinFS.storedEntryName(parentDescriptor: dirFD, leaf: name),
              let storedName = DarwinFS.entryName(stored),
              let id = UUID(uuidString: (storedName as NSString).deletingPathExtension),
              stored.elementsEqual(Self.recordFilename(for: id).utf8), seen.insert(id).inserted,
              let fd = OwnedFD(taking: DarwinFS.openat(
                  dirFD,
                  storedName,
                  flags: O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
              )),
              let st = DarwinFS.fstat(fd.rawValue), DarwinFS.isRegularFile(st)
        else { throw corrupt() }
        let data = try DarwinFS.readAllBytes(
            descriptor: fd.rawValue,
            maximumByteCount: nil,
            hintCapacity: Int(st.st_size)
        )
        let record: Record
        do { record = try decoder.decode(Record.self, from: data) } catch { throw corrupt(error) }
        guard record.id == id else { throw corrupt() }
        return record
    }

    static func missingAncestors(of url: URL) throws -> [URL] {
        var missing: [URL] = []
        var cursor = url
        while !dirExists(cursor) {
            guard errno == ENOENT else { throw DarwinFS.posixError() }
            missing.append(cursor)
            let parent = cursor.deletingLastPathComponent()
            guard parent != cursor else { throw POSIXError(.ENOENT) }
            cursor = parent
        }
        return missing
    }

    static func withFSPath(_ url: URL, _ body: (UnsafePointer<CChar>) -> Int32) -> Int32 {
        url.withUnsafeFileSystemRepresentation { ptr in
            guard let ptr else {
                errno = EINVAL
                return -1
            }
            return body(ptr)
        }
    }

    static func openDirFD(_ url: URL, noFollow: Bool) throws -> OwnedFD {
        let flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | (noFollow ? O_NOFOLLOW : 0)
        guard let fd = OwnedFD(taking: withFSPath(url) { Darwin.open($0, flags) }) else { throw DarwinFS.posixError() }
        return fd
    }

    static func chmod700(_ url: URL) throws {
        let fd = try openDirFD(url, noFollow: true)
        guard Darwin.fchmod(fd.rawValue, 0o700) == 0 else { throw DarwinFS.posixError() }
    }

    static func dirExists(_ url: URL) -> Bool {
        var st = stat()
        guard withFSPath(url, { Darwin.lstat($0, &st) }) == 0 else { return false }
        if !DarwinFS.isDirectory(st) {
            errno = ENOTDIR
            return false
        }
        return true
    }

    static func createDirIfMissing(_ url: URL) throws -> Bool {
        if withFSPath(url, { Darwin.mkdir($0, 0o700) }) == 0 { return true }
        guard errno == EEXIST, dirExists(url) else { throw DarwinFS.posixError() }
        return false
    }

    static func hierarchyChain(from url: URL, through boundary: URL?) throws -> [URL] {
        guard let boundary else { return [url] }
        var chain: [URL] = []
        var cursor = url
        while true {
            chain.append(cursor)
            if cursor == boundary { return chain }
            let parent = cursor.deletingLastPathComponent()
            guard parent != cursor else { throw POSIXError(.EINVAL) }
            cursor = parent
        }
    }

    static func syncDir(_ url: URL, _ handler: EventHandler?, _ sync: DescriptorSynchronizer) throws {
        let fd = try openDirFD(url, noFollow: true)
        try syncFD(fd.rawValue, url, handler, sync)
    }

    static func syncFD(_ fd: Int32, _ url: URL, _ handler: EventHandler?, _ sync: DescriptorSynchronizer) throws {
        guard sync(fd) == 0 else { throw DarwinFS.posixError() }
        handler?(.directorySynchronized(url))
    }
}
