import Foundation
import MarkdownCore
import PreviewKitContracts
import WorkspaceCore

extension IOSWorkspaceAccessService: IOSCoordinatedFileAccess {
    public nonisolated func read(
        _ location: IOSFileLocation, lease: any IOSWorkspaceAccessLease,
        operationID: UUID, maximumByteCount: Int
    ) async throws -> IOSCoordinatedRead {
        try await readCoordinated(
            location, lease: lease, operationID: operationID, maximumByteCount: maximumByteCount
        ).read
    }

    public nonisolated func createNewLeaf(
        at location: IOSFileLocation, data: Data,
        lease: any IOSWorkspaceAccessLease, operationID: UUID
    ) async throws -> IOSCreatedLeaf {
        try Task.checkCancellation()
        let context = try await admitDetached(location: location, lease: lease, operationID: operationID)
        do {
            let created = try await ownedCreateFile(
                context: context, location: location, data: data, operationID: operationID
            )
            let leaf = IOSPersistedLeaf(
                url: created.url, relativePath: location.relativePath,
                byteCount: data.count, providerIdentity: created.providerIdentity, root: context.rootURL
            )
            let accepted = try await MainActor.run { () throws -> (IOSWorkspaceIdentity, UInt64) in
                persistedLeaves[operationID] = leaf
                let rec = try accept(context.ticket)
                persistedLeaves[operationID] = nil
                finish(context.ticket)
                return (rec.workspaceID, rec.generation)
            }
            return Self.makeCreatedLeaf(
                operationID: operationID, workspaceID: accepted.0, generation: accepted.1,
                relativePath: location.relativePath, created: created
            )
        } catch let persisted as IOSFilePersistedButUnreadable {
            var leaf = persisted.leaf
            leaf.root = context.rootURL
            await MainActor.run { persistedLeaves[operationID] = leaf }
            try await throwUnpublishedOrClean(
                leaf,
                context: context,
                operationID: operationID,
                reason: persisted.reason
            )
        } catch let draining as IOSDrainingCoordinationFailure {
            let leaf = IOSPersistedLeaf(
                url: location.fileURL, relativePath: location.relativePath,
                byteCount: data.count, providerIdentity: nil, root: context.rootURL
            )
            throw unpublishedLeaf(
                leaf, context: context, operationID: operationID,
                reason: draining.isCancellation ? .unavailable : .coordinationFailed
            )
        } catch {
            if let leaf = await MainActor.run(body: { persistedLeaves.removeValue(forKey: operationID) }) {
                try await throwUnpublishedOrClean(
                    leaf, context: context, operationID: operationID,
                    reason: workspaceFailure(error) ?? .coordinationFailed
                )
            }
            await MainActor.run { finish(context.ticket) }
            try rethrowWorkspace(error)
        }
    }

    public nonisolated func directorySnapshot(
        for grant: IOSWorkspaceGrant, lease: any IOSWorkspaceAccessLease, requestID: UUID
    ) async throws -> IOSWorkspaceSnapshot {
        try Task.checkCancellation()
        let context = try await beginSnapshot(grant: grant, lease: lease, requestID: requestID)
        do {
            let snapshot = try await loadSnapshot(context: context, requestID: requestID)
            try Task.checkCancellation()
            try await MainActor.run {
                let rec = try accept(context.ticket)
                guard snapshot.workspaceID == rec.workspaceID, snapshot.accessGeneration == rec.generation,
                      snapshot.requestID == context.ticket.requestID
                else { throw IOSWorkspaceFailure.grantChanged }
                try publishSnapshot(snapshot, record: rec)
                finish(context.ticket)
            }
            return snapshot
        } catch let draining as IOSDrainingCoordinationFailure {
            try throwDraining(draining)
        } catch {
            let failure = workspaceFailure(error)
            await MainActor.run {
                finish(context.ticket)
                if failure == .offline, !Task.isCancelled,
                   let rec = try? accept(context.ticket), !rec.revoked, !rec.stopped
                {
                    publish(.unavailable(workspaceID: context.ticket.workspaceID, reason: .offline))
                }
            }
            try rethrowWorkspace(error)
        }
    }
}

extension IOSWorkspaceAccessService: PreviewAssetReading {
    public nonisolated func read(_ request: PreviewAssetReadRequest) async throws -> PreviewAssetReadResult {
        try Task.checkCancellation()
        let (lease, location) = try await preparePreviewRead(request)
        do {
            let outcome = try await readCoordinated(
                location, lease: lease, operationID: request.requestID, maximumByteCount: request.maximumByteCount
            )
            try await MainActor.run {
                defer { lease.release() }
                guard matchingRecord(request.access) != nil else { throw PreviewAssetReadFailure.accessChanged }
            }
            return PreviewAssetReadResult(
                requestID: request.requestID, coordinatedURL: outcome.coordinatedURL,
                bytes: outcome.read.data, access: request.access
            )
        } catch {
            await MainActor.run { lease.release() }
            if let failure = error as? PreviewAssetReadFailure { throw failure }
            if error is CancellationError { throw error }
            throw Self.previewFailure((error as? IOSWorkspaceFailure) ?? IOSWorkspaceFailureMapping.map(error))
        }
    }

    private func preparePreviewRead(
        _ request: PreviewAssetReadRequest
    ) throws -> (any IOSWorkspaceAccessLease, IOSFileLocation) {
        guard let rec = matchingRecord(request.access) else { throw PreviewAssetReadFailure.accessChanged }
        let lease: any IOSWorkspaceAccessLease
        do { lease = try acquireLease(for: rec.grant) } catch { throw PreviewAssetReadFailure.accessChanged }
        do {
            guard let relative = IOSWorkspacePathAuthority.relativeSpelling(
                root: rec.rootURL,
                file: request.resolvedURL
            )
                ?? IOSWorkspacePathAuthority.relativeSpelling(root: rec.resolvedRootURL, file: request.resolvedURL)
            else { throw PreviewAssetReadFailure.outsideRoot }
            let loc = IOSFileLocation(
                workspaceID: rec.workspaceID, accessGeneration: rec.generation, relativePath: relative,
                fileURL: IOSWorkspacePathAuthority.fileURL(
                    path: IOSWorkspacePathAuthority.joined(root: rec.rootURL, relativePath: relative)
                ),
                resourceID: nil
            )
            try authorize(loc, record: rec)
            return (lease, loc)
        } catch {
            lease.release()
            throw error
        }
    }

    private nonisolated static func previewFailure(_ failure: IOSWorkspaceFailure) -> PreviewAssetReadFailure {
        switch failure {
        case .grantChanged: .accessChanged
        case .outsideGrant, .invalidPath: .outsideRoot
        case .tooLarge: .tooLarge
        case .unsupportedType: .unsupportedType
        default: .providerFailed
        }
    }
}

extension IOSWorkspaceAccessService {
    nonisolated func readCoordinated(
        _ location: IOSFileLocation, lease: any IOSWorkspaceAccessLease,
        operationID: UUID, maximumByteCount: Int
    ) async throws -> (read: IOSCoordinatedRead, coordinatedURL: URL) {
        try Task.checkCancellation()
        let context = try await admitDetached(location: location, lease: lease, operationID: operationID)
        do {
            let payload = try await perform(context.ticket, timeout: context.timeoutNanoseconds) {
                try await context.files.readFile(
                    url: location.fileURL, relativePath: location.relativePath,
                    maximumByteCount: maximumByteCount, root: context.rootURL
                )
            }
            if payload.data.count > maximumByteCount { throw IOSWorkspaceFailure.tooLarge }
            try await MainActor.run {
                _ = try accept(context.ticket)
                finish(context.ticket)
            }
            return (IOSCoordinatedRead(operationID: operationID, location: location, data: payload.data),
                    payload.coordinatedURL)
        } catch let draining as IOSDrainingCoordinationFailure {
            try throwDraining(draining)
        } catch {
            await MainActor.run { finish(context.ticket) }
            try rethrowWorkspace(error)
        }
    }

    func admitDetached(
        location: IOSFileLocation, lease: any IOSWorkspaceAccessLease, operationID: UUID
    ) throws -> IOSDetachedAdmission {
        try admission(
            ticket: admit(location: location, lease: lease, operationID: operationID, requestID: nil),
            grant: lease.grant
        )
    }

    func beginSnapshot(
        grant: IOSWorkspaceGrant, lease: any IOSWorkspaceAccessLease, requestID: UUID
    ) throws -> IOSDetachedAdmission {
        guard lease.grant.workspaceID == grant.workspaceID, lease.grant.accessGeneration == grant.accessGeneration,
              IOSWorkspacePathAuthority.sameFile(lease.grant.rootURL, grant.rootURL)
        else { throw IOSWorkspaceFailure.grantChanged }
        let ticket: IOSOperationTicket
        if grant.scope == .directory {
            let rec = try record(for: lease)
            guard rec.workspaceID == grant.workspaceID else { throw IOSWorkspaceFailure.outsideGrant }
            guard rec.generation == grant.accessGeneration else { throw IOSWorkspaceFailure.grantChanged }
            guard rec.scope == .directory else { throw IOSWorkspaceFailure.requiresDirectoryGrant }
            rec.latestRequestID = requestID
            rec.operationCount += 1
            ticket = IOSOperationTicket(
                workspaceID: rec.workspaceID, generation: rec.generation,
                rootToken: rec.rootToken, operationID: requestID, requestID: requestID
            )
        } else {
            let relative = records[grant.workspaceID]?.displayName ?? "file"
            let loc = IOSFileLocation(
                workspaceID: grant.workspaceID, accessGeneration: grant.accessGeneration,
                relativePath: WorkspaceRelativePath(spelling: relative) == nil ? "file" : relative,
                fileURL: grant.rootURL, resourceID: nil
            )
            ticket = try admit(location: loc, lease: lease, operationID: requestID, requestID: requestID)
        }
        return admission(ticket: ticket, grant: grant)
    }

    func admission(ticket: IOSOperationTicket, grant: IOSWorkspaceGrant) -> IOSDetachedAdmission {
        let rec = records[grant.workspaceID]
        return IOSDetachedAdmission(
            ticket: ticket, files: ports.files, timeoutNanoseconds: ports.coordinationTimeoutNanoseconds,
            includesHiddenEntries: includesHiddenEntries, scope: grant.scope, rootURL: grant.rootURL,
            resolvedRootPath: rec.flatMap { try? IOSWorkspaceRootAuthority.realPath($0.rootURL) },
            displayName: rec?.displayName ?? "",
            previousIDs: IOSWorkspaceTreeBuilder.previousIDs(from: rec?.latestSnapshot)
        )
    }

    nonisolated func perform<Value: Sendable>(
        _ ticket: IOSOperationTicket, timeout: UInt64, _ body: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        try await IOSCoordinatedIOExecutor.raceDrained(
            timeoutNanoseconds: timeout, onDrain: { _ in await MainActor.run { self.finish(ticket) } }, body: body
        )
    }

    func boundedMetadata(
        url: URL, relativePath: String, root: URL,
        onDrain: @escaping @Sendable (Result<IOSWorkspaceFileItem, Error>) async -> Void
    ) async throws -> IOSWorkspaceFileItem {
        let (timeout, files) = (ports.coordinationTimeoutNanoseconds, ports.files)
        return try await IOSCoordinatedIOExecutor.raceDrained(
            timeoutNanoseconds: timeout, onDrain: onDrain,
            body: { try await files.metadata(url: url, relativePath: relativePath, root: root) }
        )
    }

    nonisolated func loadSnapshot(context: IOSDetachedAdmission, requestID: UUID) async throws -> IOSWorkspaceSnapshot {
        if context.scope == .singleFile {
            let relative = WorkspaceRelativePath(spelling: context.displayName) == nil ? "file" : context.displayName
            let item = try await perform(context.ticket, timeout: context.timeoutNanoseconds) {
                try await context.files.metadata(url: context.rootURL, relativePath: relative, root: context.rootURL)
            }
            guard let entry = IOSWorkspaceTreeBuilder.singleFileEntry(context: context, item: item) else {
                throw IOSWorkspaceFailure.invalidPath
            }
            return IOSWorkspaceSnapshot(
                workspaceID: context.ticket.workspaceID, accessGeneration: context.ticket.generation,
                requestID: requestID, entries: [entry]
            )
        }
        return try await IOSWorkspaceTreeBuilder.makeSnapshot(
            context: context, items: listTree(context: context), requestID: requestID
        )
    }

    nonisolated func listTree(context: IOSDetachedAdmission) async throws -> [IOSWorkspaceFileItem] {
        var (output, frontier, seen) = ([IOSWorkspaceFileItem](), [""], Set<[UInt8]>([[]]))
        while !frontier.isEmpty {
            try Task.checkCancellation()
            let wave = frontier
            frontier = []
            let waveResults = try await wave.count == 1
                ? [listOne(wave[0], context: context, ticket: context.ticket)]
                : try await listWaveParallel(wave, context: context, maxWorkers: 6)
            for children in waveResults {
                for child in children where seen.insert(Array(child.relativePath.utf8)).inserted {
                    // Prune before queueing: one coordinated listing per directory of `.git` is
                    // what runs a real project past the coordination deadline.
                    if child.isDirectory, IOSWorkspaceScanPruning.skipsDirectory(
                        child.relativePath, includesHiddenEntries: context.includesHiddenEntries
                    ) { continue }
                    output.append(child)
                    if child.isDirectory, !child.isSymlink { frontier.append(child.relativePath) }
                }
            }
        }
        return output
    }

    private nonisolated func listOne(
        _ parent: String, context: IOSDetachedAdmission, ticket: IOSOperationTicket
    ) async throws -> [IOSWorkspaceFileItem] {
        let dirURL: URL
        if parent.isEmpty {
            dirURL = context.rootURL
        } else {
            guard WorkspaceRelativePath(spelling: parent) != nil else { throw IOSWorkspaceFailure.invalidPath }
            dirURL = IOSWorkspacePathAuthority.fileURL(
                path: IOSWorkspacePathAuthority.joined(root: context.rootURL, relativePath: parent)
            )
        }
        return try await perform(ticket, timeout: context.timeoutNanoseconds) {
            try await context.files.list(
                url: dirURL, relativePath: parent, root: context.rootURL, resolvedRootPath: context.resolvedRootPath
            )
        }
    }

    private nonisolated func listWaveParallel(
        _ wave: [String], context: IOSDetachedAdmission, maxWorkers: Int
    ) async throws -> [[IOSWorkspaceFileItem]] {
        try await withThrowingTaskGroup(of: (Int, [IOSWorkspaceFileItem]).self) { group in
            var results = Array(repeating: [IOSWorkspaceFileItem](), count: wave.count)
            var nextIdx = 0
            func scheduleNext() {
                guard nextIdx < wave.count else { return }
                let (idx, parent) = (nextIdx, wave[nextIdx])
                nextIdx += 1
                group.addTask {
                    guard let ticket = await MainActor.run(body: {
                        self.retainOperation(workspaceID: context.ticket.workspaceID)
                    }) else { throw IOSWorkspaceFailure.grantChanged }
                    do {
                        let children = try await self.listOne(parent, context: context, ticket: ticket)
                        await MainActor.run { self.finish(ticket) }
                        return (idx, children)
                    } catch let draining as IOSDrainingCoordinationFailure {
                        try throwDraining(draining)
                    } catch {
                        await MainActor.run { self.finish(ticket) }
                        throw error
                    }
                }
            }
            for _ in 0 ..< min(maxWorkers, wave.count) {
                scheduleNext()
            }
            while let (idx, children) = try await group.next() {
                results[idx] = children
                scheduleNext()
            }
            return results
        }
    }

    private nonisolated static func makeCreatedLeaf(
        operationID: UUID, workspaceID: IOSWorkspaceIdentity, generation: UInt64,
        relativePath: String, created: IOSWorkspaceFileItem
    ) -> IOSCreatedLeaf {
        var fallbackID = Data([0x06])
        withUnsafeBytes(of: operationID.uuid) { fallbackID.append(contentsOf: $0) }
        let loc = IOSFileLocation(
            workspaceID: workspaceID, accessGeneration: generation, relativePath: relativePath,
            fileURL: created.url,
            resourceID: created.providerIdentity.map { IOSWorkspaceResourceIdentity(rawValue: $0) }
        )
        return IOSCreatedLeaf(
            operationID: operationID, location: loc,
            resourceID: IOSWorkspaceResourceIdentity(rawValue: created.providerIdentity ?? fallbackID)
        )
    }
}
