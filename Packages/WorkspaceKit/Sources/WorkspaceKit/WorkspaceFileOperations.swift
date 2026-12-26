import CoreFoundation
import Darwin
import Foundation

public protocol WorkspaceItemRecycling: AnyObject {
    func recycle(_ requests: [WorkspaceItemRecycleRequest]) async throws -> [UUID: URL]
}

public struct WorkspaceItemRecycleRequest: @unchecked Sendable {
    public let id: UUID
    public let lexicalURL: URL
    let fileReferenceURL: NSURL?

    public init(fileURL: URL) throws {
        try self.init(fileURL: fileURL, followSymlink: true)
    }

    init(fileURL: URL, followSymlink: Bool) throws {
        if !followSymlink {
            var status = stat()
            let path = try WorkspaceLiteralFileURL.absolutePath(of: fileURL)
            guard path.withCStringPreservingErrno({ Darwin.lstat($0, &status) }) == 0 else {
                throw CocoaError(.fileNoSuchFile)
            }
            if (status.st_mode & S_IFMT) == S_IFLNK {
                id = UUID()
                lexicalURL = fileURL
                fileReferenceURL = nil
                return
            }
        }
        var referenceError: Unmanaged<CFError>?
        guard let unmanagedReference = CFURLCreateFileReferenceURL(nil, fileURL as CFURL, &referenceError) else {
            if let referenceError { throw referenceError.takeRetainedValue() as Error }
            throw CocoaError(.fileReadUnknown)
        }
        let reference = unmanagedReference.takeRetainedValue()
        guard CFURLIsFileReferenceURL(reference) else { throw CocoaError(.fileReadUnknown) }
        id = UUID()
        lexicalURL = fileURL
        fileReferenceURL = reference as NSURL
    }

    public func resolvedFileURL() throws -> URL {
        guard let fileReferenceURL else { return lexicalURL }
        guard let resolved = fileReferenceURL.filePathURL else { throw CocoaError(.fileNoSuchFile) }
        return resolved
    }

    func retargeted(to lexicalURL: URL) -> WorkspaceItemRecycleRequest {
        WorkspaceItemRecycleRequest(id: id, lexicalURL: lexicalURL, fileReferenceURL: fileReferenceURL)
    }

    private init(id: UUID, lexicalURL: URL, fileReferenceURL: NSURL?) {
        self.id = id
        self.lexicalURL = lexicalURL
        self.fileReferenceURL = fileReferenceURL
    }
}

public enum WorkspaceFileOperationError: LocalizedError, Equatable {
    case emptyName
    case invalidName

    public var errorDescription: String? {
        switch self {
        case .emptyName: "The item name cannot be empty."
        case .invalidName: "The item name must be one filename without path traversal."
        }
    }
}

public struct WorkspaceFileOperations: @unchecked Sendable {
    private let recycler: any WorkspaceItemRecycling

    public init(recycler: any WorkspaceItemRecycling = NSWorkspaceItemRecycler()) {
        self.recycler = recycler
    }

    func createFile(
        named name: String,
        inDirectoryRelativePath directoryRelativePath: String,
        rootAuthority: WorkspaceFileSystemRootAuthority,
        expectingDirectory directoryExpectation: WorkspaceItemMutationExpectation
    ) -> WorkspaceItemCreationOutcome {
        do {
            return try createFile(using: makeCreationPlan(
                kind: .file, named: name, inDirectoryRelativePath: directoryRelativePath,
                rootAuthority: rootAuthority, expectingDirectory: directoryExpectation
            ))
        } catch is WorkspaceFileOperationError {
            return .notCreated(.invalidName)
        } catch {
            return .notCreated(.destinationChanged)
        }
    }

    func createFolder(
        named name: String,
        inDirectoryRelativePath directoryRelativePath: String,
        rootAuthority: WorkspaceFileSystemRootAuthority,
        expectingDirectory directoryExpectation: WorkspaceItemMutationExpectation
    ) -> WorkspaceItemCreationOutcome {
        do {
            return try createFolder(using: makeCreationPlan(
                kind: .folder, named: name, inDirectoryRelativePath: directoryRelativePath,
                rootAuthority: rootAuthority, expectingDirectory: directoryExpectation
            ))
        } catch is WorkspaceFileOperationError {
            return .notCreated(.invalidName)
        } catch {
            return .notCreated(.destinationChanged)
        }
    }

    public func makeFileCreationPlan(
        named name: String,
        inDirectoryRelativePath directoryRelativePath: String,
        rootAuthority: WorkspaceFileSystemRootAuthority,
        expectingDirectory directoryExpectation: WorkspaceItemMutationExpectation
    ) throws -> WorkspaceItemCreationPlan {
        try makeCreationPlan(
            kind: .file, named: name, inDirectoryRelativePath: directoryRelativePath,
            rootAuthority: rootAuthority, expectingDirectory: directoryExpectation
        )
    }

    public func makeFolderCreationPlan(
        named name: String,
        inDirectoryRelativePath directoryRelativePath: String,
        rootAuthority: WorkspaceFileSystemRootAuthority,
        expectingDirectory directoryExpectation: WorkspaceItemMutationExpectation
    ) throws -> WorkspaceItemCreationPlan {
        try makeCreationPlan(
            kind: .folder, named: name, inDirectoryRelativePath: directoryRelativePath,
            rootAuthority: rootAuthority, expectingDirectory: directoryExpectation
        )
    }

    public func createFile(
        using plan: WorkspaceItemCreationPlan,
        recordingCreatedArtifact: @escaping (WorkspacePreparedItemCreationArtifact) throws -> Void = { _ in }
    ) -> WorkspaceItemCreationOutcome {
        WorkspaceAnchoredItemCreator.createFile(using: plan, recordingCreatedArtifact: recordingCreatedArtifact)
    }

    public func createFolder(
        using plan: WorkspaceItemCreationPlan,
        recordingCreatedArtifact: @escaping (WorkspacePreparedItemCreationArtifact) throws -> Void = { _ in }
    ) -> WorkspaceItemCreationOutcome {
        WorkspaceAnchoredItemCreator.createDirectory(using: plan, recordingCreatedArtifact: recordingCreatedArtifact)
    }

    public func trash(
        _ source: WorkspaceFileSystemLocation,
        expecting expectation: WorkspaceItemMutationExpectation,
        sourceParentExpectation: WorkspaceItemMutationExpectation,
        stagingPlan: WorkspaceItemTrashStagingPlan
    ) async -> WorkspaceItemTrashOutcome {
        await WorkspaceAnchoredItemTrasher.trash(
            source, expecting: expectation, sourceParentExpectation: sourceParentExpectation,
            stagingPlan: stagingPlan, recycler: recycler
        )
    }

    public func makeTrashStagingPlan(for source: WorkspaceFileSystemLocation) throws -> WorkspaceItemTrashStagingPlan {
        try WorkspaceAnchoredItemTrasher.makeStagingPlan(for: source)
    }

    public func rename(
        _ source: WorkspaceFileSystemLocation,
        to newName: String,
        expecting expectation: WorkspaceItemMutationExpectation,
        sourceParentExpectation: WorkspaceItemMutationExpectation
    ) -> WorkspaceItemMutationOutcome<Void> {
        rename(source, to: newName, expecting: expectation, sourceParentExpectation: sourceParentExpectation) { _ in
            ()
        }
    }

    public func rename<Prepared>(
        _ source: WorkspaceFileSystemLocation,
        to newName: String,
        expecting expectation: WorkspaceItemMutationExpectation,
        sourceParentExpectation: WorkspaceItemMutationExpectation,
        preparingCommit: (WorkspaceItemRelocation) throws -> Prepared
    ) -> WorkspaceItemMutationOutcome<Prepared> {
        guard let validated = try? Self.validatedSingleComponentName(newName),
              let destination = source.sibling(named: validated)
        else {
            return .notMoved(.invalidName)
        }
        return WorkspaceAnchoredItemMutator.relocate(
            source, to: destination, expecting: expectation,
            sourceParentExpectation: sourceParentExpectation,
            destinationParentExpectation: sourceParentExpectation,
            preparingCommit: preparingCommit
        )
    }

    public func move(
        _ source: WorkspaceFileSystemLocation,
        to destination: WorkspaceFileSystemLocation,
        expecting expectation: WorkspaceItemMutationExpectation,
        sourceParentExpectation: WorkspaceItemMutationExpectation,
        destinationParentExpectation: WorkspaceItemMutationExpectation
    ) -> WorkspaceItemMutationOutcome<Void> {
        move(
            source, to: destination, expecting: expectation,
            sourceParentExpectation: sourceParentExpectation,
            destinationParentExpectation: destinationParentExpectation
        ) { _ in () }
    }

    // swiftlint:disable:next function_parameter_count
    public func move<Prepared>(
        _ source: WorkspaceFileSystemLocation,
        to destination: WorkspaceFileSystemLocation,
        expecting expectation: WorkspaceItemMutationExpectation,
        sourceParentExpectation: WorkspaceItemMutationExpectation,
        destinationParentExpectation: WorkspaceItemMutationExpectation,
        preparingCommit: (WorkspaceItemRelocation) throws -> Prepared
    ) -> WorkspaceItemMutationOutcome<Prepared> {
        WorkspaceAnchoredItemMutator.relocate(
            source, to: destination, expecting: expectation,
            sourceParentExpectation: sourceParentExpectation,
            destinationParentExpectation: destinationParentExpectation,
            preparingCommit: preparingCommit
        )
    }

    private func makeCreationPlan(
        kind: WorkspaceItemCreationPlanKind,
        named name: String,
        inDirectoryRelativePath directoryRelativePath: String,
        rootAuthority: WorkspaceFileSystemRootAuthority,
        expectingDirectory directoryExpectation: WorkspaceItemMutationExpectation
    ) throws -> WorkspaceItemCreationPlan {
        let validatedName = try Self.validatedSingleComponentName(name)
        let directory: String
        if directoryRelativePath.isEmpty {
            directory = ""
        } else {
            let normalized = try WorkspaceRootContainment.normalizedRelativePath(directoryRelativePath)
            guard normalized.utf8.elementsEqual(directoryRelativePath.utf8) else {
                throw WorkspaceAnchoredFileSystemError.namespaceChanged
            }
            directory = normalized
        }
        let destination = try rootAuthority.location(
            relativePath: directory.isEmpty ? validatedName : "\(directory)/\(validatedName)"
        )
        let staging = try WorkspaceAnchoredItemCreator.makeStagingLocation(
            rootAuthority: rootAuthority, excluding: destination
        )
        return WorkspaceItemCreationPlan(
            kind: kind, destination: destination, parentExpectation: directoryExpectation, stagingLocation: staging
        )
    }

    private static func validatedSingleComponentName(_ name: String) throws -> String {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw WorkspaceFileOperationError.emptyName
        }
        guard name != ".", name != "..", !name.utf8.contains(0), !name.containsPathSeparator else {
            throw WorkspaceFileOperationError.invalidName
        }
        return name
    }
}

public final class NSWorkspaceItemRecycler: WorkspaceItemRecycling, @unchecked Sendable {
    public init() {}

    public func recycle(_ requests: [WorkspaceItemRecycleRequest]) async throws -> [UUID: URL] {
        try await Task.detached(priority: .userInitiated) {
            let fileManager = FileManager()
            var results: [UUID: URL] = [:]
            for request in requests {
                try Task.checkCancellation()
                let targetURL: URL
                if let ref = request.fileReferenceURL {
                    guard ref.isFileReferenceURL(), ref.filePathURL != nil else {
                        throw CocoaError(.fileNoSuchFile)
                    }
                    targetURL = ref as URL
                } else {
                    targetURL = request.lexicalURL
                }
                var resultingURL: NSURL?
                try fileManager.trashItem(at: targetURL, resultingItemURL: &resultingURL)
                guard let resultingURL else { throw CocoaError(.fileWriteUnknown) }
                results[request.id] = resultingURL as URL
            }
            return results
        }.value
    }
}
