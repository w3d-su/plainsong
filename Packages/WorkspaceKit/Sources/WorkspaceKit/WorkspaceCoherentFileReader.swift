import CryptoKit
import Darwin
import Foundation

/// Stable physical identity obtained without following the final path component.
public struct WorkspaceFileSystemIdentity: Sendable, Hashable {
    public let device: UInt64
    public let inode: UInt64

    public init(device: UInt64, inode: UInt64) {
        self.device = device
        self.inode = inode
    }
}

/// High-resolution metadata sampled from one open file descriptor.
public struct WorkspaceCoherentFileMetadata: Sendable, Equatable {
    public let identity: WorkspaceFileSystemIdentity
    public let byteCount: Int64
    public let modificationSeconds: Int64
    public let modificationNanoseconds: Int64
    public let changeSeconds: Int64
    public let changeNanoseconds: Int64

    public init(
        identity: WorkspaceFileSystemIdentity,
        byteCount: Int64,
        modificationSeconds: Int64,
        modificationNanoseconds: Int64,
        changeSeconds: Int64,
        changeNanoseconds: Int64
    ) {
        self.identity = identity
        self.byteCount = byteCount
        self.modificationSeconds = modificationSeconds
        self.modificationNanoseconds = modificationNanoseconds
        self.changeSeconds = changeSeconds
        self.changeNanoseconds = changeNanoseconds
    }
}

public struct WorkspaceCoherentFileSnapshot: Sendable, Equatable {
    public let text: String
    public let exactBytes: Data
    public let sha256Digest: String
    public let metadata: WorkspaceCoherentFileMetadata

    public init(
        text: String,
        exactBytes: Data,
        sha256Digest: String,
        metadata: WorkspaceCoherentFileMetadata
    ) {
        self.text = text
        self.exactBytes = exactBytes
        self.sha256Digest = sha256Digest
        self.metadata = metadata
    }
}

public enum WorkspaceCoherentFileReadOutcome: Sendable, Equatable {
    case loaded(WorkspaceCoherentFileSnapshot)
    case missing, symbolicLink, notRegularFile, unreadable, invalidUTF8, namespaceChanged, unstable, cancelled
}

public protocol WorkspaceCoherentFileReading: Sendable {
    func readCoherentFile(at url: URL) async -> WorkspaceCoherentFileReadOutcome
    func readCoherentFile(at location: WorkspaceFileSystemLocation) async -> WorkspaceCoherentFileReadOutcome
}

public extension WorkspaceCoherentFileReading {
    func readCoherentFile(at location: WorkspaceFileSystemLocation) async -> WorkspaceCoherentFileReadOutcome {
        await readCoherentFile(at: location.fileURL)
    }
}

/// Reads one literal path from one stable descriptor under a single security-scoped lease.
public struct WorkspaceCoherentFileReader: WorkspaceCoherentFileReading, Sendable {
    enum Event: Equatable {
        case accessBegan, cancelled, accessEnded
        case preflight(Int), rootAnchored(Int), parentAnchored(Int), opened(Int), bytesRead(Int)
        case postflight(Int), digestChunk(Int), retry(Int)
        case componentOpened(Int, String)
        case readChunk(Int, Int)
    }

    let retryLimit: Int
    let eventHandler: (@Sendable (Event) -> Void)?

    public init(retryLimit: Int = 3) {
        self.retryLimit = max(1, retryLimit)
        eventHandler = nil
    }

    init(retryLimit: Int = 3, eventHandler: @escaping @Sendable (Event) -> Void) {
        self.retryLimit = max(1, retryLimit)
        self.eventHandler = eventHandler
    }

    public func readCoherentFile(at url: URL) async -> WorkspaceCoherentFileReadOutcome {
        guard let location = try? WorkspaceFileSystemLocation(fileURL: url) else { return .unreadable }
        return await readCoherentFile(at: location)
    }

    private enum ReadAttemptOutcome {
        case success(WorkspaceAnchoredFileSystem.ReadResult)
        case failure(WorkspaceCoherentFileReadOutcome)
    }

    public func readCoherentFile(at location: WorkspaceFileSystemLocation) async -> WorkspaceCoherentFileReadOutcome {
        let attemptOutcome = WorkspaceAnchoredFileSystem
            .withSecurityScopedAccess(to: location) { () -> ReadAttemptOutcome in
                eventHandler?(.accessBegan)
                defer { eventHandler?(.accessEnded) }
                for attempt in 0 ..< retryLimit {
                    if Task.isCancelled { eventHandler?(.cancelled); return .failure(.cancelled) }
                    eventHandler?(.preflight(attempt))
                    if Task.isCancelled { eventHandler?(.cancelled); return .failure(.cancelled) }
                    let result = readAttempt(at: location, attempt: attempt)
                    if case .failure(.unstable) = result, attempt + 1 < retryLimit {
                        if Task.isCancelled { eventHandler?(.cancelled); return .failure(.cancelled) }
                        eventHandler?(.retry(attempt))
                        continue
                    }
                    return result
                }
                return .failure(.unstable)
            }
        switch attemptOutcome {
        case let .success(read): return prepareSnapshot(from: read)
        case let .failure(outcome): return outcome
        }
    }

    private func readAttempt(
        at location: WorkspaceFileSystemLocation,
        attempt: Int
    ) -> ReadAttemptOutcome {
        let hooks = anchoredHooks(for: attempt)
        do {
            return try .success(WorkspaceAnchoredFileSystem.read(location, maximumByteCount: nil, hooks: hooks))
        } catch let error as WorkspaceAnchoredFileSystemError {
            return .failure(mapReadError(error))
        } catch {
            return .failure(.unreadable)
        }
    }

    private func anchoredHooks(for attempt: Int) -> WorkspaceAnchoredFileSystem.Hooks {
        guard let handler = eventHandler else { return .production }
        return .init(eventHandler: { event in
            switch event {
            case .rootAnchored: handler(.rootAnchored(attempt))
            case let .componentOpened(comp): handler(.componentOpened(attempt, comp))
            case .parentAnchored: handler(.parentAnchored(attempt))
            case .fileOpened: handler(.opened(attempt))
            case let .readChunk(chunk, _, _): handler(.readChunk(attempt, chunk))
            case .bytesRead: handler(.bytesRead(attempt))
            case .postflight: handler(.postflight(attempt))
            default: break
            }
        })
    }

    private func mapReadError(_ error: WorkspaceAnchoredFileSystemError) -> WorkspaceCoherentFileReadOutcome {
        switch error {
        case .missing:
            return .missing
        case .symbolicLink:
            return .symbolicLink
        case .notRegularFile:
            return .notRegularFile
        case .changedIdentity, .namespaceChanged:
            return .namespaceChanged
        case .changedContent, .unstable:
            return .unstable
        case .cancelled:
            eventHandler?(.cancelled)
            return .cancelled
        default:
            return .unreadable
        }
    }

    private func prepareSnapshot(from result: WorkspaceAnchoredFileSystem
        .ReadResult) -> WorkspaceCoherentFileReadOutcome
    {
        if Task.isCancelled { eventHandler?(.cancelled); return .cancelled }
        guard let text = String(data: result.data, encoding: .utf8) else { return .invalidUTF8 }
        if Task.isCancelled { eventHandler?(.cancelled); return .cancelled }

        let digest: String
        if let handler = eventHandler {
            var hasher = SHA256()
            let chunk = 64 * 1024
            var offset = 0
            var index = 0
            while offset < result.data.count {
                if Task.isCancelled { handler(.cancelled); return .cancelled }
                let end = min(offset + chunk, result.data.count)
                hasher.update(data: result.data[offset ..< end])
                handler(.digestChunk(index))
                offset = end
                index += 1
            }
            if Task.isCancelled { handler(.cancelled); return .cancelled }
            digest = SHA256Hex.hexString(from: hasher.finalize())
        } else {
            digest = SHA256Hex.digest(of: result.data)
            if Task.isCancelled { return .cancelled }
        }
        return .loaded(WorkspaceCoherentFileSnapshot(
            text: text, exactBytes: result.data, sha256Digest: digest, metadata: result.metadata
        ))
    }

    static func metadata(from fileStatus: stat) -> WorkspaceCoherentFileMetadata {
        DarwinFS.metadata(from: fileStatus)
    }

    static func isRegularFile(_ fileStatus: stat) -> Bool {
        DarwinFS.isRegularFile(fileStatus)
    }
}

public enum WorkspaceNoFollowFileStatus: Sendable, Equatable {
    case regular(WorkspaceFileSystemIdentity)
    case missing, symbolicLink, notRegularFile, unreadable
}

public enum WorkspaceNoFollowFileTargetState: Sendable, Equatable {
    case regular(WorkspaceFileSystemIdentity)
    case missing
}

public struct WorkspaceNoFollowFileTargetInspection: Sendable, Equatable {
    public let state: WorkspaceNoFollowFileTargetState
    public let canonicalLocation: WorkspaceFileSystemLocation
    public let parentIsCaseSensitive: Bool

    public init(
        state: WorkspaceNoFollowFileTargetState,
        canonicalLocation: WorkspaceFileSystemLocation,
        parentIsCaseSensitive: Bool
    ) {
        self.state = state
        self.canonicalLocation = canonicalLocation
        self.parentIsCaseSensitive = parentIsCaseSensitive
    }
}

public enum WorkspaceNoFollowFileInspector {
    public static func inspectFileTarget(
        at location: WorkspaceFileSystemLocation
    ) throws -> WorkspaceNoFollowFileTargetInspection {
        try WorkspaceAnchoredFileSystem.withSecurityScopedAccess(to: location) {
            try WorkspaceAnchoredFileSystem.inspectFileTarget(location)
        }
    }

    public static func status(at url: URL) -> WorkspaceNoFollowFileStatus {
        guard let location = try? WorkspaceFileSystemLocation(fileURL: url) else { return .unreadable }
        return status(at: location)
    }

    public static func status(at location: WorkspaceFileSystemLocation) -> WorkspaceNoFollowFileStatus {
        do {
            let metadata = try WorkspaceAnchoredFileSystem.withSecurityScopedAccess(to: location) {
                try WorkspaceAnchoredFileSystem.validate(location)
            }
            return .regular(metadata.identity)
        } catch let error as WorkspaceAnchoredFileSystemError {
            return switch error {
            case .missing: .missing
            case .symbolicLink: .symbolicLink
            case .notRegularFile: .notRegularFile
            default: .unreadable
            }
        } catch {
            return .unreadable
        }
    }
}
