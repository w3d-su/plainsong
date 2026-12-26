import Foundation

public struct WorkspaceSearchFileReadResult: Sendable, Equatable {
    public let data: Data
    public let fileAuthority: WorkspaceSearchFileAuthority?

    public init(data: Data, fileAuthority: WorkspaceSearchFileAuthority?) {
        self.data = data
        self.fileAuthority = fileAuthority
    }
}

/// Sendable boundary for bounded search reads. Tests can inject failures, delays, and order.
public protocol WorkspaceSearchFileReading: Sendable {
    func physicalPreflightError(at url: URL) -> WorkspaceSearchFileReadError?
    func readFile(at url: URL, maximumByteCount: Int) async throws -> Data
    func validateFile(at location: WorkspaceFileSystemLocation) async throws
    func readFile(at location: WorkspaceFileSystemLocation, maximumByteCount: Int) async throws -> Data
    func validateFileAuthority(at location: WorkspaceFileSystemLocation) async throws -> WorkspaceSearchFileAuthority?
    func readFileWithAuthority(
        at location: WorkspaceFileSystemLocation,
        maximumByteCount: Int
    ) async throws -> WorkspaceSearchFileReadResult
}

public extension WorkspaceSearchFileReading {
    func physicalPreflightError(at url: URL) -> WorkspaceSearchFileReadError? {
        guard FileManager.default.fileExists(atPath: url.path) else { return .disappeared }
        guard FileManager.default.isReadableFile(atPath: url.path),
              (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        else { return .unreadable }
        return nil
    }

    func validateFile(at location: WorkspaceFileSystemLocation) async throws {
        switch WorkspaceNoFollowFileInspector.status(at: location) {
        case .regular: break
        case .missing: throw WorkspaceSearchFileReadError.disappeared
        case .symbolicLink: throw WorkspaceSearchFileReadError.symbolicLink
        case .notRegularFile: throw WorkspaceSearchFileReadError.notRegularFile
        case .unreadable: throw WorkspaceSearchFileReadError.unreadable
        }
        if let error = physicalPreflightError(at: location.fileURL) {
            throw error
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
        at location: WorkspaceFileSystemLocation,
        maximumByteCount: Int
    ) async throws -> WorkspaceSearchFileReadResult {
        try await WorkspaceSearchFileReadResult(
            data: readFile(at: location, maximumByteCount: maximumByteCount),
            fileAuthority: nil
        )
    }
}

public enum WorkspaceSearchFileReadError: Error, Sendable, Equatable {
    case disappeared, unreadable, symbolicLink, notRegularFile
}

/// Anchored no-follow bounded reader used by production workspace search.
///
/// Uses the 3-syscall `openat(O_NOFOLLOW_ANY)` fast path when no instrumentation callback
/// is attached, and preserves the full per-step event stream for race/authority tests.
public struct WorkspaceSearchDiskFileReader: WorkspaceSearchFileReading {
    let retryLimit: Int
    let eventHandler: (@Sendable (Event) -> Void)?

    var supportsFastCache: Bool {
        eventHandler == nil
    }

    public init() {
        retryLimit = 3
        eventHandler = nil
    }

    init(retryLimit: Int = 3, eventHandler: @escaping @Sendable (Event) -> Void) {
        self.retryLimit = max(1, retryLimit)
        self.eventHandler = eventHandler
    }

    public func readFile(at url: URL, maximumByteCount: Int) async throws -> Data {
        let location = try WorkspaceFileSystemLocation(fileURL: url)
        return try await readFile(at: location, maximumByteCount: maximumByteCount)
    }

    public func validateFile(at location: WorkspaceFileSystemLocation) async throws {
        _ = try await validateFileAuthority(at: location)
    }

    public func validateFileAuthority(
        at location: WorkspaceFileSystemLocation
    ) async throws -> WorkspaceSearchFileAuthority? {
        try Task.checkCancellation()
        do {
            let metadata: WorkspaceCoherentFileMetadata = if eventHandler == nil {
                try WorkspaceAnchoredFileSystem.fastValidateReadOnly(
                    rootAuthority: location.rootAuthority,
                    relativePath: location.relativePath
                )
            } else {
                try WorkspaceAnchoredFileSystem.withSecurityScopedAccess(to: location) {
                    try WorkspaceAnchoredFileSystem.validate(
                        location,
                        hooks: .init(eventHandler: { emit($0, attempt: 0, locationPath: location.relativePath) })
                    )
                }
            }
            try Task.checkCancellation()
            return WorkspaceSearchFileAuthority(location: location, identity: metadata.identity)
        } catch {
            throw Self.searchError(from: error)
        }
    }

    public func readFile(at location: WorkspaceFileSystemLocation, maximumByteCount: Int) async throws -> Data {
        try await readFileWithAuthority(at: location, maximumByteCount: maximumByteCount).data
    }

    public func readFileWithAuthority(
        at location: WorkspaceFileSystemLocation,
        maximumByteCount: Int
    ) async throws -> WorkspaceSearchFileReadResult {
        try Task.checkCancellation()
        let byteCap = max(0, maximumByteCount)
        do {
            if eventHandler == nil {
                return try readFileFastPath(at: location, byteCap: byteCap)
            }
            return try readFileInstrumented(at: location, byteCap: byteCap)
        } catch {
            throw Self.searchError(from: error)
        }
    }

    private func readFileFastPath(
        at location: WorkspaceFileSystemLocation,
        byteCap: Int
    ) throws -> WorkspaceSearchFileReadResult {
        for attempt in 0 ..< retryLimit {
            do {
                let result = try WorkspaceAnchoredFileSystem.fastReadOnly(
                    rootAuthority: location.rootAuthority,
                    relativePath: location.relativePath,
                    maximumByteCount: byteCap
                )
                return WorkspaceSearchFileReadResult(
                    data: result.data,
                    fileAuthority: WorkspaceSearchFileAuthority(
                        location: location,
                        identity: result.metadata.identity
                    )
                )
            } catch WorkspaceAnchoredFileSystemError.unstable where attempt + 1 < retryLimit {
                continue
            }
        }
        throw WorkspaceAnchoredFileSystemError.unstable
    }

    private func readFileInstrumented(
        at location: WorkspaceFileSystemLocation,
        byteCap: Int
    ) throws -> WorkspaceSearchFileReadResult {
        try WorkspaceAnchoredFileSystem.withSecurityScopedAccess(to: location) {
            for attempt in 0 ..< retryLimit {
                do {
                    let result = try WorkspaceAnchoredFileSystem.read(
                        location,
                        maximumByteCount: byteCap,
                        hooks: .init(eventHandler: {
                            emit($0, attempt: attempt, locationPath: location.relativePath)
                        })
                    )
                    return WorkspaceSearchFileReadResult(
                        data: result.data,
                        fileAuthority: WorkspaceSearchFileAuthority(
                            location: location,
                            identity: result.metadata.identity
                        )
                    )
                } catch WorkspaceAnchoredFileSystemError.unstable where attempt + 1 < retryLimit {
                    eventHandler?(.retry(attempt, location.relativePath))
                    continue
                }
            }
            throw WorkspaceAnchoredFileSystemError.unstable
        }
    }
}

extension WorkspaceSearchDiskFileReader {
    enum Event: Equatable {
        case rootAnchored(Int, String)
        case componentOpened(Int, String, String)
        case parentAnchored(Int, String)
        case fileOpened(Int, String)
        case readChunk(Int, Int, Int, Int, String)
        case postflight(Int, String)
        case retry(Int, String)
    }

    private func emit(_ event: WorkspaceAnchoredFileSystem.Event, attempt: Int, locationPath: String) {
        switch event {
        case .rootAnchored: eventHandler?(.rootAnchored(attempt, locationPath))
        case let .componentOpened(component): eventHandler?(.componentOpened(attempt, component, locationPath))
        case .parentAnchored: eventHandler?(.parentAnchored(attempt, locationPath))
        case .fileOpened: eventHandler?(.fileOpened(attempt, locationPath))
        case let .readChunk(chunk, requested, returned):
            eventHandler?(.readChunk(attempt, chunk, requested, returned, locationPath))
        case .postflight: eventHandler?(.postflight(attempt, locationPath))
        case .separateStagingAnchored, .temporaryFileCreated, .temporaryFilePrepared,
             .willCommit, .didCommit, .displacedEntryCaptured, .willRollback,
             .didRollback, .namespaceValidated, .bytesRead:
            break
        }
    }

    private static func searchError(from error: Error) -> Error {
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
