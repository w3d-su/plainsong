import CoreFoundation
import Darwin
import Foundation

public protocol WorkspaceItemRecycling: AnyObject {
    func recycle(_ requests: [WorkspaceItemRecycleRequest]) async throws -> [UUID: URL]
}

public struct WorkspaceItemRecycleRequest: @unchecked Sendable {
    public let id: UUID
    public let lexicalURL: URL
    /// Names the item itself, also when it is a symbolic link.
    let fileReferenceURL: NSURL

    public init(fileURL: URL) throws {
        var refErr: Unmanaged<CFError>?
        guard let unmanaged = CFURLCreateFileReferenceURL(nil, fileURL as CFURL, &refErr) else {
            throw (refErr?.takeRetainedValue() as Error?) ?? CocoaError(.fileReadUnknown)
        }
        let ref = unmanaged.takeRetainedValue()
        guard CFURLIsFileReferenceURL(ref) else { throw CocoaError(.fileReadUnknown) }
        id = UUID()
        lexicalURL = fileURL
        fileReferenceURL = ref as NSURL
    }

    public func resolvedFileURL() throws -> URL {
        guard let resolved = fileReferenceURL.filePathURL else { throw CocoaError(.fileNoSuchFile) }
        return resolved
    }

    func retargeted(to lexicalURL: URL) -> Self {
        .init(
            id: id,
            lexicalURL: lexicalURL,
            fileReferenceURL: fileReferenceURL
        )
    }

    private init(id: UUID, lexicalURL: URL, fileReferenceURL: NSURL) {
        self.id = id
        self.lexicalURL = lexicalURL
        self.fileReferenceURL = fileReferenceURL
    }
}

public enum WorkspaceFileOperationError: LocalizedError, Equatable {
    case emptyName, invalidName, nameTooLong, pathTooLong

    public var errorDescription: String? {
        switch self {
        case .emptyName: "The item name cannot be empty."
        case .invalidName: "The item name must be one filename without path traversal."
        case .nameTooLong: "The item name is too long."
        case .pathTooLong:
            "The path from the workspace folder is too long. Shorten the name or choose a folder closer to the root."
        }
    }
}

public struct WorkspaceFileOperations: @unchecked Sendable {
    /// The longest name in UTF-16 units, which APFS and HFS+ count instead of bytes.
    public static let maximumNameLength = Int(NAME_MAX)

    private let recycler: any WorkspaceItemRecycling
    public init(recycler: any WorkspaceItemRecycling = NSWorkspaceItemRecycler()) {
        self.recycler = recycler
    }

    func createFile(
        named name: String, inDirectoryRelativePath dir: String,
        rootAuthority: WorkspaceFileSystemRootAuthority, expectingDirectory exp: WorkspaceItemMutationExpectation
    ) -> WorkspaceItemCreationOutcome {
        createItem(kind: .file, named: name, in: dir, rootAuthority: rootAuthority, expecting: exp)
    }

    func createFolder(
        named name: String, inDirectoryRelativePath dir: String,
        rootAuthority: WorkspaceFileSystemRootAuthority, expectingDirectory exp: WorkspaceItemMutationExpectation
    ) -> WorkspaceItemCreationOutcome {
        createItem(kind: .folder, named: name, in: dir, rootAuthority: rootAuthority, expecting: exp)
    }

    public func makeFileCreationPlan(
        named name: String, inDirectoryRelativePath directoryRelativePath: String,
        rootAuthority: WorkspaceFileSystemRootAuthority,
        expectingDirectory directoryExpectation: WorkspaceItemMutationExpectation
    ) throws -> WorkspaceItemCreationPlan {
        try makeCreationPlan(
            kind: .file,
            named: name,
            in: directoryRelativePath,
            rootAuthority: rootAuthority,
            expecting: directoryExpectation
        )
    }

    public func makeFolderCreationPlan(
        named name: String, inDirectoryRelativePath directoryRelativePath: String,
        rootAuthority: WorkspaceFileSystemRootAuthority,
        expectingDirectory directoryExpectation: WorkspaceItemMutationExpectation
    ) throws -> WorkspaceItemCreationPlan {
        try makeCreationPlan(
            kind: .folder,
            named: name,
            in: directoryRelativePath,
            rootAuthority: rootAuthority,
            expecting: directoryExpectation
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
        _ source: WorkspaceFileSystemLocation, expecting expectation: WorkspaceItemMutationExpectation,
        sourceParentExpectation: WorkspaceItemMutationExpectation, stagingPlan: WorkspaceItemTrashStagingPlan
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
        _ source: WorkspaceFileSystemLocation, to newName: String,
        expecting expectation: WorkspaceItemMutationExpectation,
        sourceParentExpectation: WorkspaceItemMutationExpectation
    ) -> WorkspaceItemMutationOutcome<Void> {
        rename(source, to: newName, expecting: expectation, sourceParentExpectation: sourceParentExpectation) { _ in
            ()
        }
    }

    public func rename<Prepared>(
        _ source: WorkspaceFileSystemLocation, to newName: String,
        expecting expectation: WorkspaceItemMutationExpectation,
        sourceParentExpectation: WorkspaceItemMutationExpectation,
        preparingCommit: (WorkspaceItemRelocation) throws -> Prepared
    ) -> WorkspaceItemMutationOutcome<Prepared> {
        guard let validated = try? Self.validatedSingleComponentName(newName),
              let destination = source.sibling(named: validated)
        else { return .notMoved(.invalidName) }
        return WorkspaceAnchoredItemMutator.relocate(
            source, to: destination, expecting: expectation,
            sourceParentExpectation: sourceParentExpectation, destinationParentExpectation: sourceParentExpectation,
            preparingCommit: preparingCommit
        )
    }

    public func move(
        _ source: WorkspaceFileSystemLocation, to destination: WorkspaceFileSystemLocation,
        expecting expectation: WorkspaceItemMutationExpectation,
        sourceParentExpectation: WorkspaceItemMutationExpectation,
        destinationParentExpectation: WorkspaceItemMutationExpectation
    ) -> WorkspaceItemMutationOutcome<Void> {
        move(
            source, to: destination, expecting: expectation,
            sourceParentExpectation: sourceParentExpectation, destinationParentExpectation: destinationParentExpectation
        ) { _ in () }
    }

    // swiftlint:disable:next function_parameter_count
    public func move<Prepared>(
        _ source: WorkspaceFileSystemLocation, to destination: WorkspaceFileSystemLocation,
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

    private func createItem(
        kind: WorkspaceItemCreationPlanKind, named name: String, in dir: String,
        rootAuthority: WorkspaceFileSystemRootAuthority, expecting exp: WorkspaceItemMutationExpectation
    ) -> WorkspaceItemCreationOutcome {
        do {
            let plan = try makeCreationPlan(
                kind: kind,
                named: name,
                in: dir,
                rootAuthority: rootAuthority,
                expecting: exp
            )
            return kind == .file ? createFile(using: plan) : createFolder(using: plan)
        } catch is WorkspaceFileOperationError {
            return .notCreated(.invalidName)
        } catch {
            return .notCreated(.destinationChanged)
        }
    }

    private func makeCreationPlan(
        kind: WorkspaceItemCreationPlanKind, named name: String, in dirPath: String,
        rootAuthority: WorkspaceFileSystemRootAuthority, expecting exp: WorkspaceItemMutationExpectation
    ) throws -> WorkspaceItemCreationPlan {
        let validatedName = try Self.validatedSingleComponentName(name)
        let dir: String
        if dirPath.isEmpty {
            dir = ""
        } else {
            let normalized = try WorkspaceRootContainment.normalizedRelativePath(dirPath)
            guard normalized.utf8.elementsEqual(dirPath.utf8)
            else { throw WorkspaceAnchoredFileSystemError.namespaceChanged }
            dir = normalized
        }
        let destination = try rootAuthority
            .location(relativePath: dir.isEmpty ? validatedName : "\(dir)/\(validatedName)")
        let staging = try WorkspaceAnchoredItemCreator.makeStagingLocation(
            rootAuthority: rootAuthority,
            excluding: destination
        )
        return .init(kind: kind, destination: destination, parentExpectation: exp, stagingLocation: staging)
    }

    private static func validatedSingleComponentName(_ name: String) throws -> String {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw WorkspaceFileOperationError.emptyName }
        guard name != ".", name != "..", !name.utf8.contains(0), !name.containsPathSeparator else {
            throw WorkspaceFileOperationError.invalidName
        }
        guard name.utf16.count <= maximumNameLength else { throw WorkspaceFileOperationError.nameTooLong }
        return name
    }
}

public final class NSWorkspaceItemRecycler: WorkspaceItemRecycling, @unchecked Sendable {
    private let makeFileManager: @Sendable () -> FileManager

    public init() {
        makeFileManager = { FileManager() }
    }

    init(makeFileManager: @escaping @Sendable () -> FileManager) {
        self.makeFileManager = makeFileManager
    }

    public func recycle(_ requests: [WorkspaceItemRecycleRequest]) async throws -> [UUID: URL] {
        try await Task.detached(priority: .userInitiated) { [makeFileManager] in
            let fm = makeFileManager()
            var results: [UUID: URL] = [:]
            for req in requests {
                results[req.id] = try Self.trash(req, using: fm)
            }
            return results
        }.value
    }

    private static func trash(_ req: WorkspaceItemRecycleRequest, using fm: FileManager) throws -> URL {
        var resultingURL: NSURL?
        let ref = req.fileReferenceURL
        guard ref.isFileReferenceURL(), ref.filePathURL != nil else { throw CocoaError(.fileNoSuchFile) }
        // Bridging the reference to `URL` turns it into a path, so another file that took the
        // name would be trashed. Pass the captured object straight to the Objective-C method.
        let selector = NSSelectorFromString("trashItemAtURL:resultingItemURL:error:")
        typealias Trash = @convention(c) (
            AnyObject, Selector, NSURL,
            AutoreleasingUnsafeMutablePointer<NSURL?>?, AutoreleasingUnsafeMutablePointer<NSError?>?
        ) -> ObjCBool
        guard fm.responds(to: selector) else { throw CocoaError(.featureUnsupported) }
        let implementation = unsafeBitCast(fm.method(for: selector), to: Trash.self)
        var error: NSError?
        guard implementation(fm, selector, ref, &resultingURL, &error).boolValue else {
            throw error ?? CocoaError(.fileWriteUnknown)
        }
        guard let resultingURL else { throw CocoaError(.fileWriteUnknown) }
        return resultingURL as URL
    }
}
