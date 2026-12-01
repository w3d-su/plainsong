import Darwin
import Foundation
import WorkspaceCore

/// A caller-created write-ahead intent for one Trash mutation. Callers can persist both
/// locations before any namespace change.
///
/// The selected entry is staged under its own literal leaf name inside a unique hidden
/// root-level directory, so the recycler moves it into the Trash under the name the user
/// knows rather than under a hidden staging name (2026-12-02).
public struct WorkspaceItemTrashStagingPlan: Sendable, Hashable {
    /// The staged entry: `<stagingDirectoryLocation>/<source leaf>`.
    public let stagingLocation: WorkspaceFileSystemLocation
    /// The `.plainsong-trash-<uuid>` directory created at the workspace root for this Trash
    /// only. It is removed once the staged slot is empty again.
    public let stagingDirectoryLocation: WorkspaceFileSystemLocation
    public let rootParentExpectation: WorkspaceItemMutationExpectation
}

public extension WorkspaceAnchoredItemTrasher {
    static func makeStagingPlan(
        for source: WorkspaceFileSystemLocation
    ) throws -> WorkspaceItemTrashStagingPlan {
        let rootAuthority = source.rootAuthority
        guard let leaf = source.relativePath.splitOnPathSeparator().last.map(String.init) else {
            throw WorkspaceItemMutationFailure.invalidName
        }
        let rootParentExpectation = rootAuthority.directoryMutationExpectation
        for _ in 0 ..< 16 {
            let name = stagingDirectoryPrefix + UUID().uuidString.lowercased()
            let directory = try rootAuthority.location(relativePath: name)
            let stagingLocation = try rootAuthority.location(relativePath: "\(name)/\(leaf)")
            guard try WorkspaceNoFollowItemInspector.inspectParent(
                of: directory
            ) == rootParentExpectation else {
                throw WorkspaceItemMutationFailure.destinationChanged
            }
            do {
                _ = try WorkspaceNoFollowItemInspector.inspect(at: directory)
            } catch WorkspaceAnchoredFileSystemError.missing {
                return WorkspaceItemTrashStagingPlan(
                    stagingLocation: stagingLocation,
                    stagingDirectoryLocation: directory,
                    rootParentExpectation: rootParentExpectation
                )
            }
        }
        throw WorkspaceItemMutationFailure.destinationExists
    }

    /// The hidden root-level staging directory that holds `stagedLocation`, or `nil` when the
    /// location is not a staged entry inside one. Journals written before 2026-12-02 staged
    /// the entry itself at the root-level name; those have no directory to clean up.
    static func stagingDirectory(
        containing stagedLocation: WorkspaceFileSystemLocation
    ) -> WorkspaceFileSystemLocation? {
        let components = stagedLocation.relativePath.splitOnPathSeparator()
        guard components.count == 2, isStagingDirectoryName(components[0]) else {
            return nil
        }
        return try? stagedLocation.rootAuthority.location(relativePath: String(components[0]))
    }

    /// Recovery's retained source for an entry still in its staging directory.
    ///
    /// `WorkspaceAnchoredItemMutator.restoreIndeterminateRelocation` accepts only a leaf of
    /// its own root authority. This captures the staging directory reached through the
    /// workspace root's anchored walk and returns the staged leaf under it. A root-level
    /// location (the earlier single-entry layout) is returned unchanged.
    static func retainedStagedEntryLocation(
        for stagedLocation: WorkspaceFileSystemLocation
    ) throws -> WorkspaceFileSystemLocation {
        guard let directory = stagingDirectory(containing: stagedLocation),
              let leaf = stagedLocation.relativePath.splitOnPathSeparator().last
        else {
            return stagedLocation
        }
        let anchoredDirectory = try WorkspaceNoFollowItemInspector.inspectParent(of: stagedLocation)
        let authority = try WorkspaceFileSystemRootAuthority(
            rootURL: directory.fileURL,
            securityScopedURL: stagedLocation.securityScopedURL
        )
        guard authority.directoryMutationExpectation == anchoredDirectory,
              try WorkspaceNoFollowItemInspector.inspectParent(of: stagedLocation)
              == anchoredDirectory
        else {
            throw WorkspaceItemMutationFailure.sourceChanged
        }
        return try authority.location(relativePath: String(leaf))
    }

    /// Removes the emptied staging directory that held `stagedLocation` once recovery has
    /// proven where the item is. Only an empty directory can be removed, and nothing is
    /// removed while the staged slot may still hold an entry.
    static func removeEmptyStagingDirectory(
        containing stagedLocation: WorkspaceFileSystemLocation
    ) -> WorkspaceTrashStagingCleanupState {
        guard let directory = stagingDirectory(containing: stagedLocation) else {
            return .notCreated
        }
        return removeStagingDirectory(
            directory,
            stagedLocation: stagedLocation,
            rootParentExpectation: stagedLocation.rootAuthority.directoryMutationExpectation,
            expecting: nil
        )
    }
}

extension WorkspaceAnchoredItemTrasher {
    static let stagingDirectoryPrefix = ".plainsong-trash-"

    enum StagingDirectoryCreation {
        case created(WorkspaceItemMutationExpectation)
        case notCreated(WorkspaceItemMutationFailure)
        /// The directory exists but could not be proven durable or identified.
        case createdButUnproven(WorkspaceItemMutationExpectation?, WorkspaceItemMutationFailure)
    }

    static func isStagingDirectoryName(_ name: Substring) -> Bool {
        name.hasPrefix(stagingDirectoryPrefix)
            && UUID(uuidString: String(name.dropFirst(stagingDirectoryPrefix.count))) != nil
    }

    static func validate(
        stagingPlan: WorkspaceItemTrashStagingPlan,
        for source: WorkspaceFileSystemLocation
    ) throws {
        let directory = stagingPlan.stagingDirectoryLocation
        guard directory.rootAuthority == source.rootAuthority,
              stagingPlan.stagingLocation.rootAuthority == source.rootAuthority
        else {
            throw WorkspaceItemMutationFailure.differentRootAuthority
        }
        guard stagingPlan.rootParentExpectation
            == directory.rootAuthority.directoryMutationExpectation
        else {
            throw WorkspaceItemMutationFailure.destinationChanged
        }
        let directoryName = directory.relativePath
        guard let sourceLeaf = source.relativePath.splitOnPathSeparator().last,
              !directoryName.containsPathSeparator,
              isStagingDirectoryName(Substring(directoryName)),
              stagingPlan.stagingLocation.relativePath.utf8
                  .elementsEqual("\(directoryName)/\(sourceLeaf)".utf8)
        else {
            throw WorkspaceItemMutationFailure.destinationChanged
        }
        guard try WorkspaceNoFollowItemInspector.inspectParent(of: directory)
            == stagingPlan.rootParentExpectation
        else {
            throw WorkspaceItemMutationFailure.destinationChanged
        }
    }

    /// Creates the plan's directory exclusively through the retained root descriptor. A name
    /// that already exists is never adopted, so a racer or an earlier attempt's retained
    /// staging cannot receive this item.
    static func createStagingDirectory(
        for plan: WorkspaceItemTrashStagingPlan
    ) -> StagingDirectoryCreation {
        let directory = plan.stagingDirectoryLocation
        do {
            return try WorkspaceAnchoredFileSystem.withSecurityScopedAccess(to: directory) {
                try WorkspaceAnchoredFileSystem.withAnchoredParent(
                    at: directory,
                    hooks: .production
                ) { chain, parentDescriptor, leaf in
                    try WorkspaceAnchoredFileSystem.validateDirectoryMutationExpectation(
                        parentDescriptor: parentDescriptor,
                        expectation: plan.rootParentExpectation
                    )
                    try chain.validateNamespace()
                    let result = leaf.withCStringPreservingErrno {
                        Darwin.mkdirat(parentDescriptor, $0, 0o700)
                    }
                    guard result == 0 else {
                        return .notCreated(errno == EEXIST ? .destinationExists : .unreadable)
                    }
                    let entry: WorkspaceAnchoredFileSystem.DirectoryEntryIdentity
                    do {
                        entry = try WorkspaceAnchoredFileSystem.directoryEntryIdentity(
                            parentDescriptor: parentDescriptor,
                            component: leaf
                        )
                    } catch {
                        return .createdButUnproven(nil, .namespaceChanged)
                    }
                    guard entry.isDirectory else {
                        return .createdButUnproven(nil, .namespaceChanged)
                    }
                    do {
                        try WorkspaceAnchoredFileSystem.syncDirectory(parentDescriptor)
                        try chain.validateNamespace()
                    } catch {
                        return .createdButUnproven(entry.mutationExpectation, .durabilityFailed)
                    }
                    return .created(entry.mutationExpectation)
                }
            }
        } catch WorkspaceAnchoredFileSystemError.cancelled {
            return .notCreated(.cancelled)
        } catch {
            return .notCreated(error as? WorkspaceItemMutationFailure ?? .destinationChanged)
        }
    }

    /// Removes the staging directory after the staged slot is proven empty. With a captured
    /// directory identity the entry must still be that directory. Darwin has no
    /// identity-checked `rmdir`, but `rmdir` only removes an empty directory, so the residual
    /// between the check and the removal cannot remove user content.
    static func removeStagingDirectory(
        _ directory: WorkspaceFileSystemLocation,
        stagedLocation: WorkspaceFileSystemLocation,
        rootParentExpectation: WorkspaceItemMutationExpectation,
        expecting directoryExpectation: WorkspaceItemMutationExpectation?
    ) -> WorkspaceTrashStagingCleanupState {
        guard stagedSlotIsEmpty(stagedLocation) else {
            return .removalIndeterminate(stagedLocation)
        }
        let removed: Bool
        do {
            removed = try WorkspaceAnchoredFileSystem.withSecurityScopedAccess(to: directory) {
                try WorkspaceAnchoredFileSystem.withAnchoredParent(
                    at: directory,
                    hooks: .production
                ) { chain, parentDescriptor, leaf in
                    try WorkspaceAnchoredFileSystem.validateDirectoryMutationExpectation(
                        parentDescriptor: parentDescriptor,
                        expectation: rootParentExpectation
                    )
                    let entry: WorkspaceAnchoredFileSystem.DirectoryEntryIdentity
                    do {
                        entry = try WorkspaceAnchoredFileSystem.directoryEntryIdentity(
                            parentDescriptor: parentDescriptor,
                            component: leaf
                        )
                    } catch WorkspaceAnchoredFileSystemError.missing {
                        return true
                    }
                    guard entry.isDirectory,
                          directoryExpectation.map({ $0 == entry.mutationExpectation }) ?? true
                    else {
                        return false
                    }
                    try chain.validateNamespace()
                    let result = leaf.withCStringPreservingErrno {
                        Darwin.unlinkat(parentDescriptor, $0, AT_REMOVEDIR)
                    }
                    guard result == 0 || errno == ENOENT else { return false }
                    try WorkspaceAnchoredFileSystem.syncDirectory(parentDescriptor)
                    do {
                        _ = try WorkspaceAnchoredFileSystem.directoryEntryIdentity(
                            parentDescriptor: parentDescriptor,
                            component: leaf
                        )
                        return false
                    } catch WorkspaceAnchoredFileSystemError.missing {
                        return true
                    }
                }
            }
        } catch {
            removed = false
        }
        return removed ? .removed : .removalIndeterminate(stagedLocation)
    }

    static func stagedSlotIsEmpty(_ stagedLocation: WorkspaceFileSystemLocation) -> Bool {
        do {
            _ = try WorkspaceNoFollowItemInspector.inspect(at: stagedLocation)
            return false
        } catch WorkspaceAnchoredFileSystemError.missing {
            return true
        } catch {
            return false
        }
    }
}
