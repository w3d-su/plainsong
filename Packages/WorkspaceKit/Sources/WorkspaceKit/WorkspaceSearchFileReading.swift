import Foundation

public struct WorkspaceSearchFileReadResult: Sendable, Equatable {
    public let data: Data
    public let fileAuthority: WorkspaceSearchFileAuthority?

    public init(data: Data, fileAuthority: WorkspaceSearchFileAuthority?) {
        (self.data, self.fileAuthority) = (data, fileAuthority)
    }
}

/// Sendable boundary for bounded search reads. Tests can inject failures, delays, and order.
public protocol WorkspaceSearchFileReading: Sendable {
    /// Revalidates the resolved physical target immediately before overlay or disk selection.
    /// A `nil` result means the URL is a readable regular file at this instant.
    func physicalPreflightError(at url: URL) -> WorkspaceSearchFileReadError?
    /// Returns no more than `maximumByteCount` bytes.
    func readFile(at url: URL, maximumByteCount: Int) async throws -> Data
    /// Validates one physical target beneath an immutable root authority. Production
    /// implementations must reject every symlink component.
    func validateFile(at location: WorkspaceFileSystemLocation) async throws
    func readFile(at location: WorkspaceFileSystemLocation, maximumByteCount: Int) async throws -> Data
    func validateFileAuthority(at location: WorkspaceFileSystemLocation) async throws -> WorkspaceSearchFileAuthority?
    func readFileWithAuthority(
        at location: WorkspaceFileSystemLocation, maximumByteCount: Int
    ) async throws -> WorkspaceSearchFileReadResult
}

public extension WorkspaceSearchFileReading {
    func physicalPreflightError(at url: URL) -> WorkspaceSearchFileReadError? {
        guard FileManager.default.fileExists(atPath: url.path) else { return .disappeared }
        let regular = (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        return FileManager.default.isReadableFile(atPath: url.path) && regular ? nil : .unreadable
    }

    func validateFile(at location: WorkspaceFileSystemLocation) async throws {
        switch WorkspaceNoFollowFileInspector.status(at: location) {
        case .regular: if let err = physicalPreflightError(at: location.fileURL) { throw err }
        case .missing: throw WorkspaceSearchFileReadError.disappeared
        case .symbolicLink: throw WorkspaceSearchFileReadError.symbolicLink
        case .notRegularFile: throw WorkspaceSearchFileReadError.notRegularFile
        case .unreadable: throw WorkspaceSearchFileReadError.unreadable
        }
    }

    func readFile(at location: WorkspaceFileSystemLocation, maximumByteCount: Int) async throws -> Data {
        try await readFile(at: location.fileURL, maximumByteCount: maximumByteCount)
    }

    func validateFileAuthority(at location: WorkspaceFileSystemLocation) async throws -> WorkspaceSearchFileAuthority? {
        try await validateFile(at: location)
        return nil
    }

    func readFileWithAuthority(
        at location: WorkspaceFileSystemLocation, maximumByteCount: Int
    ) async throws -> WorkspaceSearchFileReadResult {
        try await .init(data: readFile(at: location, maximumByteCount: maximumByteCount), fileAuthority: nil)
    }
}

/// Optional typed errors for injected readers. Other read errors are reported as unreadable.
public enum WorkspaceSearchFileReadError: Error, Sendable, Equatable {
    case disappeared, unreadable, symbolicLink, notRegularFile
}

/// Anchored no-follow bounded reader; uses 3-syscall `openat(O_NOFOLLOW_ANY)` fast path in production.
public struct WorkspaceSearchDiskFileReader: WorkspaceSearchFileReading {
    enum Event: Equatable {
        case rootAnchored(Int, String), parentAnchored(Int, String), fileOpened(Int, String)
        case componentOpened(Int, String, String), readChunk(Int, Int, Int, Int, String)
        case postflight(Int, String), retry(Int, String)
    }

    let retryLimit: Int
    let eventHandler: (@Sendable (Event) -> Void)?
    var supportsFastRead: Bool {
        eventHandler == nil
    }

    public init() {
        (retryLimit, eventHandler) = (3, nil)
    }

    init(retryLimit: Int = 3, eventHandler: @escaping @Sendable (Event) -> Void) {
        (self.retryLimit, self.eventHandler) = (max(1, retryLimit), eventHandler)
    }

    public func readFile(at url: URL, maximumByteCount: Int) async throws -> Data {
        try await readFile(at: WorkspaceFileSystemLocation(fileURL: url), maximumByteCount: maximumByteCount)
    }

    public func validateFile(at location: WorkspaceFileSystemLocation) async throws {
        _ = try await validateFileAuthority(at: location)
    }

    public func validateFileAuthority(
        at location: WorkspaceFileSystemLocation
    ) async throws -> WorkspaceSearchFileAuthority? {
        try Task.checkCancellation()
        do {
            let meta = if eventHandler == nil {
                try WorkspaceAnchoredFileSystem.fastValidateReadOnly(
                    rootAuthority: location.rootAuthority, relativePath: location.relativePath
                )
            } else {
                try WorkspaceAnchoredFileSystem.withSecurityScopedAccess(to: location) {
                    try WorkspaceAnchoredFileSystem.validate(
                        location, hooks: .init(eventHandler: { emit($0, 0, location.relativePath) })
                    )
                }
            }
            try Task.checkCancellation()
            return WorkspaceSearchFileAuthority(location: location, identity: meta.identity)
        } catch { throw Self.searchError(from: error) }
    }

    public func readFile(at location: WorkspaceFileSystemLocation, maximumByteCount: Int) async throws -> Data {
        try await readFileWithAuthority(at: location, maximumByteCount: maximumByteCount).data
    }

    public func readFileWithAuthority(
        at location: WorkspaceFileSystemLocation, maximumByteCount: Int
    ) async throws -> WorkspaceSearchFileReadResult {
        try Task.checkCancellation()
        let cap = max(0, maximumByteCount)
        do {
            let res: WorkspaceAnchoredFileSystem.ReadResult = if eventHandler == nil {
                try Self.fastRead(location.rootAuthority, location.relativePath, maxBytes: cap, retries: retryLimit)
            } else {
                try WorkspaceAnchoredFileSystem.withSecurityScopedAccess(to: location) {
                    try Self.retry(retryLimit, onRetry: { eventHandler?(.retry($0, location.relativePath)) }, body: {
                        try WorkspaceAnchoredFileSystem.read(
                            location, maximumByteCount: cap,
                            hooks: .init(eventHandler: { [attempt = $0] in emit($0, attempt, location.relativePath) })
                        )
                    })
                }
            }
            return .init(data: res.data, fileAuthority: .init(location: location, identity: res.metadata.identity))
        } catch { throw Self.searchError(from: error) }
    }

    static func fastRead(
        _ root: WorkspaceFileSystemRootAuthority, _ path: String, maxBytes: Int, retries: Int = 3
    ) throws -> WorkspaceAnchoredFileSystem.ReadResult {
        do {
            return try retry(retries, body: { _ in
                try WorkspaceAnchoredFileSystem.fastReadOnly(
                    rootAuthority: root,
                    relativePath: path,
                    maximumByteCount: maxBytes
                )
            })
        } catch { throw searchError(from: error) }
    }

    private static func retry<T>(_ limit: Int, onRetry: ((Int) -> Void)? = nil, body: (Int) throws -> T) throws -> T {
        for attempt in 0 ..< limit {
            do { return try body(attempt) } catch WorkspaceAnchoredFileSystemError.unstable where attempt + 1 < limit {
                onRetry?(attempt)
            }
        }
        throw WorkspaceAnchoredFileSystemError.unstable
    }

    private func emit(_ event: WorkspaceAnchoredFileSystem.Event, _ attempt: Int, _ path: String) {
        switch event {
        case .rootAnchored: eventHandler?(.rootAnchored(attempt, path))
        case let .componentOpened(comp): eventHandler?(.componentOpened(attempt, comp, path))
        case .parentAnchored: eventHandler?(.parentAnchored(attempt, path))
        case .fileOpened: eventHandler?(.fileOpened(attempt, path))
        case let .readChunk(chunk, req, ret): eventHandler?(.readChunk(attempt, chunk, req, ret, path))
        case .postflight: eventHandler?(.postflight(attempt, path))
        default: break
        }
    }

    static func searchError(from error: Error) -> Error {
        guard let anchored = error as? WorkspaceAnchoredFileSystemError else { return error }
        return switch anchored {
        case .missing: WorkspaceSearchFileReadError.disappeared
        case .symbolicLink: WorkspaceSearchFileReadError.symbolicLink
        case .notRegularFile: WorkspaceSearchFileReadError.notRegularFile
        case .cancelled: CancellationError()
        default: WorkspaceSearchFileReadError.unreadable
        }
    }
}
