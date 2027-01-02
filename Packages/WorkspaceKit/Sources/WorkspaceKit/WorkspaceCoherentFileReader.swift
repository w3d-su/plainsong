import CryptoKit
import Darwin
import Foundation

private typealias Anchored = WorkspaceAnchoredFileSystem
private typealias AnchoredError = WorkspaceAnchoredFileSystemError
private typealias Location = WorkspaceFileSystemLocation

/// Stable physical identity obtained without following the final path component.
public struct WorkspaceFileSystemIdentity: Sendable, Hashable {
    public let device: UInt64
    public let inode: UInt64
    public init(device: UInt64, inode: UInt64) {
        self.device = device
        self.inode = inode
    }

    init(exportStatus status: stat) {
        self = DarwinFS.identity(from: status)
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
        identity: WorkspaceFileSystemIdentity, byteCount: Int64,
        modificationSeconds: Int64, modificationNanoseconds: Int64,
        changeSeconds: Int64, changeNanoseconds: Int64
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

    public init(text: String, exactBytes: Data, sha256Digest: String, metadata: WorkspaceCoherentFileMetadata) {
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
        case componentOpened(Int, String), readChunk(Int, Int)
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
        guard let loc = try? Location(fileURL: url) else { return .unreadable }
        return await readCoherentFile(at: loc)
    }

    public func readCoherentFile(at location: WorkspaceFileSystemLocation) async -> WorkspaceCoherentFileReadOutcome {
        let outcome: (Anchored.ReadResult?, WorkspaceCoherentFileReadOutcome?) =
            Anchored.withSecurityScopedAccess(to: location) {
                eventHandler?(.accessBegan)
                defer { eventHandler?(.accessEnded) }
                for attempt in 0 ..< retryLimit {
                    if Task.isCancelled {
                        eventHandler?(.cancelled)
                        return (nil, .cancelled)
                    }
                    eventHandler?(.preflight(attempt))
                    if Task.isCancelled {
                        eventHandler?(.cancelled)
                        return (nil, .cancelled)
                    }
                    do {
                        return try (Anchored.read(location, maximumByteCount: nil, hooks: anchoredHooks(attempt)), nil)
                    } catch let err as AnchoredError {
                        let mapped = mapReadError(err)
                        if mapped == .unstable, attempt + 1 < retryLimit {
                            if Task.isCancelled {
                                eventHandler?(.cancelled)
                                return (nil, .cancelled)
                            }
                            eventHandler?(.retry(attempt))
                            continue
                        }
                        return (nil, mapped)
                    } catch { return (nil, .unreadable) }
                }
                return (nil, .unstable)
            }
        return outcome.0.map(prepareSnapshot) ?? outcome.1 ?? .unreadable
    }

    private func anchoredHooks(_ attempt: Int) -> Anchored.Hooks {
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

    private func mapReadError(_ error: AnchoredError) -> WorkspaceCoherentFileReadOutcome {
        switch error {
        case .missing: return .missing
        case .symbolicLink: return .symbolicLink
        case .notRegularFile: return .notRegularFile
        case .changedIdentity, .namespaceChanged: return .namespaceChanged
        case .changedContent, .unstable: return .unstable
        case .cancelled:
            eventHandler?(.cancelled)
            return .cancelled
        default: return .unreadable
        }
    }

    private func prepareSnapshot(_ result: Anchored.ReadResult) -> WorkspaceCoherentFileReadOutcome {
        if Task.isCancelled {
            eventHandler?(.cancelled)
            return .cancelled
        }
        guard let text = String(data: result.data, encoding: .utf8) else { return .invalidUTF8 }
        if Task.isCancelled {
            eventHandler?(.cancelled)
            return .cancelled
        }
        let digest: String
        if let handler = eventHandler {
            var hasher = SHA256()
            var offset = 0
            var index = 0
            while offset < result.data.count {
                if Task.isCancelled {
                    handler(.cancelled)
                    return .cancelled
                }
                let end = min(offset + 64 * 1024, result.data.count)
                hasher.update(data: result.data[offset ..< end])
                handler(.digestChunk(index))
                offset = end
                index += 1
            }
            if Task.isCancelled {
                handler(.cancelled)
                return .cancelled
            }
            digest = SHA256Hex.hexString(from: hasher.finalize())
        } else {
            digest = SHA256Hex.digest(of: result.data)
            if Task.isCancelled { return .cancelled }
        }
        return .loaded(.init(text: text, exactBytes: result.data, sha256Digest: digest, metadata: result.metadata))
    }

    static func metadata(from st: stat) -> WorkspaceCoherentFileMetadata {
        DarwinFS.metadata(from: st)
    }

    static func isRegularFile(_ st: stat) -> Bool {
        DarwinFS.isRegularFile(st)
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
        try Anchored.withSecurityScopedAccess(to: location) { try Anchored.inspectFileTarget(location) }
    }

    public static func status(at url: URL) -> WorkspaceNoFollowFileStatus {
        (try? WorkspaceFileSystemLocation(fileURL: url)).map(status(at:)) ?? .unreadable
    }

    public static func status(at location: WorkspaceFileSystemLocation) -> WorkspaceNoFollowFileStatus {
        do {
            return try .regular(Anchored.withSecurityScopedAccess(to: location) { try Anchored.validate(location) }
                .identity)
        } catch let error as AnchoredError {
            return switch error {
            case .missing: .missing
            case .symbolicLink: .symbolicLink
            case .notRegularFile: .notRegularFile
            default: .unreadable
            }
        } catch { return .unreadable }
    }
}
