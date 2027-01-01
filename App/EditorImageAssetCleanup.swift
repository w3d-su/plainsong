import Darwin
import Foundation
import WorkspaceKit

enum EditorImageAssetDiscardEvent: Equatable {
    case willRename(originalLeafName: String)
    case didRename(originalLeafName: String, recoveryLeafName: String)
    case didValidateRecovery(recoveryLeafName: String)
}

typealias EditorImageAssetDiscardEventHandler = @Sendable (EditorImageAssetDiscardEvent) throws -> Void
typealias EditorImageAssetDirectorySynchronizer = (Int32) throws -> Void
typealias EditorImageAssetNamespaceInspector = (Int32, String) -> EditorImageAssetNamespaceEntryInspection
typealias EditorImageAssetDescriptorLinkInspector = (Int32) -> EditorImageAssetDescriptorLinkInspection

struct EditorImageAssetDiscardOutcome {
    var didChangeWorkspace = false
    var issues: [String] = []
    var userFacingIssue: EditorImageAssetDiscardIssue? {
        issues.isEmpty ? nil : EditorImageAssetDiscardIssue(details: issues)
    }
}

struct EditorImageAssetDiscardIssue: LocalizedError {
    let details: [String]
    var errorDescription: String? {
        "Plainsong preserved image data because it changed or could not be safely removed: "
            + details.joined(separator: "; ")
    }
}

/// What cleanup of one asset left behind. No artifact means nothing of it remains.
struct EditorImageAssetDiscardDisposition {
    var artifacts: [EditorImageAssetPreservedArtifact] = []
    var didChangeWorkspace = false
}

struct EditorImageAssetPreservedArtifact {
    let location: EditorImageAssetPreservedLocation
    let reason: String
    let isRecovery: Bool

    func description(of subject: String) -> String {
        "\(subject) preserved at \(isRecovery ? "recovery location " : "")\(location.userFacingDescription) (\(reason))"
    }
}

struct EditorImageAssetPreservedLocation {
    let currentPath: String?
    let identity: WorkspaceFileSystemIdentity?
    let leafNameHint: String

    var userFacingDescription: String {
        if let currentPath { return currentPath }
        let identity = identity.map { "device \($0.device), inode \($0.inode)" } ?? "unknown identity"
        return "an unavailable visible path (\(identity); leaf hint \(leafNameHint))"
    }
}

func discardEditorImageAssets(
    _ assets: [CreatedEditorImageAsset], rootURL: URL, eventHandler: EditorImageAssetDiscardEventHandler? = nil
) -> EditorImageAssetDiscardOutcome {
    discardEditorImageAssets(
        assets, rootURL: rootURL, directorySynchronizer: synchronizeEditorImageAssetDirectory,
        eventHandler: eventHandler
    )
}

func discardEditorImageAssets(
    _ assets: [CreatedEditorImageAsset], rootURL: URL, directorySynchronizer: EditorImageAssetDirectorySynchronizer,
    namespaceInspector: EditorImageAssetNamespaceInspector = inspectEditorImageAssetNamespaceEntry,
    descriptorLinkInspector: EditorImageAssetDescriptorLinkInspector = inspectEditorImageAssetDescriptorLinks,
    eventHandler: EditorImageAssetDiscardEventHandler? = nil
) -> EditorImageAssetDiscardOutcome {
    func run(_ asset: CreatedEditorImageAsset) -> EditorImageAssetDiscardDisposition {
        withoutActuallyEscaping(directorySynchronizer) { synchronize in
            withoutActuallyEscaping(namespaceInspector) { inspectNamespace in
                withoutActuallyEscaping(descriptorLinkInspector) { inspectLinks in
                    EditorImageAssetDiscard(
                        asset: asset, synchronizeDirectory: synchronize, inspectNamespace: inspectNamespace,
                        inspectLinks: inspectLinks, eventHandler: eventHandler
                    ).run()
                }
            }
        }
    }
    return SecurityScopedAccess.withAccess(to: rootURL) {
        var outcome = EditorImageAssetDiscardOutcome()
        for asset in assets where asset.claimDiscard() {
            let disposition = run(asset)
            outcome.didChangeWorkspace = outcome.didChangeWorkspace || disposition.didChangeWorkspace
            outcome.issues += disposition.artifacts.map { $0.description(of: "asset") }
        }
        return outcome
    }
}

/// Darwin has no atomic compare-identity-and-unlink, so cleanup never deletes by name: a watcher
/// could replace the entry between the check and the unlink. It renames the entry exclusively to a
/// visible recovery name, makes that durable, then keeps and reports whatever it acquired. Darwin
/// cannot prove which entry a rename acquired either, so every rename also reports that unknown.
/// There is no second rename: moving a file back could move a replacement.
struct EditorImageAssetDiscard {
    private let asset: CreatedEditorImageAsset
    private let recoveryName: String
    private let synchronizeDirectory: EditorImageAssetDirectorySynchronizer
    private let inspectNamespace: EditorImageAssetNamespaceInspector
    private let inspectLinks: EditorImageAssetDescriptorLinkInspector
    private let eventHandler: EditorImageAssetDiscardEventHandler?

    init(
        asset: CreatedEditorImageAsset,
        synchronizeDirectory: @escaping EditorImageAssetDirectorySynchronizer = synchronizeEditorImageAssetDirectory,
        inspectNamespace: @escaping EditorImageAssetNamespaceInspector = inspectEditorImageAssetNamespaceEntry,
        inspectLinks: @escaping EditorImageAssetDescriptorLinkInspector = inspectEditorImageAssetDescriptorLinks,
        eventHandler: EditorImageAssetDiscardEventHandler? = nil
    ) {
        self.asset = asset
        self.synchronizeDirectory = synchronizeDirectory
        self.inspectNamespace = inspectNamespace
        self.inspectLinks = inspectLinks
        self.eventHandler = eventHandler
        let pathExtension = (asset.leafName as NSString).pathExtension
        recoveryName = "Plainsong-preserved-\(UUID().uuidString)" + (pathExtension.isEmpty ? "" : ".\(pathExtension)")
    }

    private var directory: Int32 {
        asset.directory.descriptor
    }

    func run() -> EditorImageAssetDiscardDisposition {
        if let disposition = preflight() { return disposition }
        do { try eventHandler?(.willRename(originalLeafName: asset.leafName)) } catch {
            return keptOriginal(error.localizedDescription)
        }
        guard secureEditorImageRename(parentDescriptor: directory, from: asset.leafName, to: recoveryName) == 0 else {
            let failure = errno
            if failure == ENOENT {
                return .init(artifacts: linkedAsset(
                    "published name disappeared before cleanup, but the created asset remains linked elsewhere"
                ))
            }
            return preflight() ?? keptOriginal(editorImageErrorDescription(failure))
        }
        return .init(artifacts: renamedArtifacts(), didChangeWorkspace: true)
    }

    /// `nil` when the published name still holds the created file, so cleanup may rename it.
    private func preflight() -> EditorImageAssetDiscardDisposition? {
        switch inspectEditorImageAssetNamespaceEntry(directoryDescriptor: directory, leafName: asset.leafName) {
        case .missing:
            return .init(artifacts: linkedAsset(
                "published name is missing, but the created asset remains linked elsewhere"
            ))
        case let .indeterminate(reason):
            return keptOriginal(reason)
        case let .present(entry):
            if entry.fileType == S_IFREG, entry.identity == asset.proof.identity { return nil }
            return .init(artifacts: [.init(
                location: editorImageAssetPreservedLocationForNamespaceEntry(
                    directoryDescriptor: directory, leafName: asset.leafName, fallbackIdentity: entry.identity
                ),
                reason: "namespace entry no longer names the created asset", isRecovery: false
            )] + linkedAsset())
        }
    }

    private func renamedArtifacts() -> [EditorImageAssetPreservedArtifact] {
        let unproven = unknownEntry("the recovery rename cannot atomically prove which entry it acquired")
        do { try synchronizeDirectory(directory) } catch {
            return unsynchronizedArtifacts("could not durably record recovery path: \(error.localizedDescription)")
        }
        let entry: EditorImageAssetNamespaceEntrySnapshot
        switch inspectNamespace(directory, recoveryName) {
        case let .present(snapshot): entry = snapshot
        case .missing:
            return [unproven] + linkedAsset(
                "recovery entry disappeared before it could be inspected", isRecovery: true
            )
        case let .indeterminate(reason):
            return [unproven, unknownEntry("recovery entry could not be inspected: \(reason)")] + linkedAsset()
        }
        let retained = retain(entry)
        func observed(_ reason: String) -> EditorImageAssetPreservedArtifact {
            .init(location: location(of: entry, retained: retained), reason: reason, isRecovery: true)
        }
        do {
            try eventHandler?(.didRename(originalLeafName: asset.leafName, recoveryLeafName: recoveryName))
        } catch { return [unproven, observed("post-rename observed artifact: \(error.localizedDescription)")] }
        guard entry.fileType == S_IFREG, entry.identity == asset.proof.identity else {
            return [
                unknownEntry("the entry acquired by the recovery rename has no atomic provenance proof"),
                observed("current recovery namespace occupant was observed after the durable rename " +
                    "and is not proof of the entry acquired by rename"),
            ] + linkedAsset()
        }
        if let problem = recoveryProblem() {
            return [unproven, .init(
                location: editorImageAssetPreservedLocation(
                    descriptor: asset.descriptor, leafNameHint: recoveryName
                ),
                reason: "post-rename observed artifact: \(problem)", isRecovery: true
            )]
        }
        do { try eventHandler?(.didValidateRecovery(recoveryLeafName: recoveryName)) } catch {
            return [unproven, observed("post-rename observed artifact: \(error.localizedDescription)")]
        }
        return [unproven, observed("post-rename observed artifact: " + (
            recoveryProblem() == nil
                ? "exact created bytes retained because identity-conditional unlink is unavailable"
                : "recovery entry changed after validation; no file was removed"
        ))]
    }

    private func unsynchronizedArtifacts(_ reason: String) -> [EditorImageAssetPreservedArtifact] {
        var artifacts = [
            unknownEntry(reason + "; the entry acquired by the recovery rename could not be rebound"),
        ]
        var occupant: EditorImageAssetPreservedLocation?
        switch inspectNamespace(directory, recoveryName) {
        case .missing: break
        case let .present(entry):
            let location = editorImageAssetPreservedLocationForNamespaceEntry(
                directoryDescriptor: directory, leafName: recoveryName, fallbackIdentity: entry.identity
            )
            occupant = location
            artifacts.append(.init(
                location: location,
                reason: "current recovery namespace occupant was observed after the durability failure " +
                    "and is not proof of the entry acquired by rename",
                isRecovery: true
            ))
        case let .indeterminate(inspection):
            let unknown = unknownEntry("current recovery namespace occupant could not be inspected after the " +
                "durability failure: \(inspection)")
            occupant = unknown.location
            artifacts.append(unknown)
        }
        return artifacts + linkedAsset().filter { created in
            guard let occupant else { return true }
            return created.location.identity != occupant.identity
                || created.location.currentPath != occupant.currentPath
        }
    }

    /// `nil` while the recovery name holds the exact created bytes.
    private func recoveryProblem() -> String? {
        do {
            let current = try editorImageAssetContentProof(descriptor: asset.descriptor)
            try validateEditorImageNamespaceEntry(
                directoryDescriptor: directory, leafName: recoveryName, expectedIdentity: asset.proof.identity
            )
            return current == asset.proof
                ? nil : "acquired namespace entry did not contain the exact created bytes"
        } catch { return error.localizedDescription }
    }

    private func keptOriginal(_ reason: String) -> EditorImageAssetDiscardDisposition {
        .init(artifacts: [.init(
            location: editorImageAssetPreservedLocation(descriptor: asset.descriptor, leafNameHint: asset.leafName),
            reason: reason, isRecovery: false
        )])
    }

    /// The created file, unless its descriptor proves that no name links to it any more.
    private func linkedAsset(
        _ reason: String = "created asset remains linked outside its published name", isRecovery: Bool = false
    ) -> [EditorImageAssetPreservedArtifact] {
        switch inspectLinks(asset.descriptor) {
        case .unlinked: []
        case .linked: [.init(
                location: editorImageAssetPreservedLocation(
                    descriptor: asset.descriptor, leafNameHint: asset.leafName
                ),
                reason: reason, isRecovery: isRecovery
            )]
        case let .indeterminate(inspection): [.init(
                location: .init(currentPath: nil, identity: asset.proof.identity, leafNameHint: asset.leafName),
                reason: "cleanup could not prove the created asset was unlinked: \(inspection)",
                isRecovery: isRecovery
            )]
        }
    }

    private func unknownEntry(_ reason: String) -> EditorImageAssetPreservedArtifact {
        .init(
            location: .init(currentPath: nil, identity: nil, leafNameHint: recoveryName),
            reason: reason, isRecovery: true
        )
    }

    private func retain(_ entry: EditorImageAssetNamespaceEntrySnapshot) -> EditorImageDescriptor? {
        let raw = openEditorImageAssetLeaf(directoryDescriptor: directory, leafName: recoveryName)
        guard raw >= 0 else { return nil }
        let descriptor = EditorImageDescriptor(raw)
        var status = stat()
        guard Darwin.fstat(raw, &status) == 0, EditorImageAssetNamespaceEntrySnapshot(status) == entry else {
            return nil
        }
        return descriptor
    }

    private func location(
        of entry: EditorImageAssetNamespaceEntrySnapshot, retained: EditorImageDescriptor?
    ) -> EditorImageAssetPreservedLocation {
        if let retained {
            let location = editorImageAssetPreservedLocation(
                descriptor: retained.rawValue, leafNameHint: recoveryName
            )
            if location.identity == entry.identity, location.currentPath != nil { return location }
        }
        return editorImageAssetPreservedLocationForNamespaceEntry(
            directoryDescriptor: directory, leafName: recoveryName, fallbackIdentity: entry.identity
        )
    }
}
