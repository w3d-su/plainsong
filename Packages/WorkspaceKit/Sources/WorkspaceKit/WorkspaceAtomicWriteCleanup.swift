import Darwin
import Foundation

extension WorkspaceAnchoredFileSystem {
    struct ArtifactTarget {
        let name: String
        let location: WorkspaceFileSystemLocation
        let expectedID: WorkspaceFileSystemIdentity?
        let borrowedFD: Int32?
    }

    struct ArtifactRemovalResult {
        let state: WorkspaceFileWriteArtifactState
        let failureReason: WorkspaceAnchoredFileSystemError?
    }

    private enum ArtifactIdentityObservation {
        case matches, missingOrDifferent, failed(WorkspaceAnchoredFileSystemError)
    }

    private struct ArtifactQuarantineFailure: Error { let result: ArtifactRemovalResult }

    struct ArtifactCleaner {
        let chain: DirectoryDescriptorChain
        let parent: Int32
        let hooks: Hooks

        func remove(_ target: ArtifactTarget, unlinkCall: InjectedCall) -> WorkspaceFileWriteArtifactState {
            removeResult(target, unlinkCall: unlinkCall, syncCall: .syncCleanupDirectory).state
        }

        func removeResult(
            _ target: ArtifactTarget, unlinkCall: InjectedCall, syncCall: InjectedCall
        ) -> ArtifactRemovalResult {
            guard let expectedID = target.expectedID else {
                return .init(state: .removalIndeterminate(target.location), failureReason: .cleanupFailed)
            }
            let quarantined: (name: String, loc: WorkspaceFileSystemLocation)
            do {
                quarantined = try quarantine(target, expectedID, unlinkCall)
            } catch let fail as ArtifactQuarantineFailure {
                return fail.result
            } catch {
                return .init(state: .removalIndeterminate(target.location), failureReason: normalizedError(error))
            }
            let candidates = [(quarantined.name, quarantined.loc), (target.name, target.location)]
            if let unlinkErr = unlinkQuarantined(quarantined, target, expectedID, candidates) { return unlinkErr }
            return verifyRemoved(quarantined.loc, candidates, expectedID, syncCall)
        }

        func state(
            named name: String, loc: WorkspaceFileSystemLocation, expectedID: WorkspaceFileSystemIdentity
        ) -> WorkspaceFileWriteArtifactState {
            state(candidates: [(name, loc)], fallback: loc, expectedID: expectedID)
        }

        func state(
            candidates: [(String, WorkspaceFileSystemLocation)],
            fallback: WorkspaceFileSystemLocation, expectedID: WorkspaceFileSystemIdentity
        ) -> WorkspaceFileWriteArtifactState {
            for (name, loc) in candidates {
                switch observe(name, expectedID) {
                case .matches: return .retained(loc)
                case .missingOrDifferent: continue
                case .failed: return .removalIndeterminate(fallback)
                }
            }
            return .removalIndeterminate(fallback)
        }

        private func quarantine(
            _ target: ArtifactTarget, _ expectedID: WorkspaceFileSystemIdentity, _ unlinkCall: InjectedCall
        ) throws -> (name: String, loc: WorkspaceFileSystemLocation) {
            do {
                try chain.validateNamespace()
                try validateArtifact(target.name, expectedID)
            } catch {
                throw ArtifactQuarantineFailure(result: .init(
                    state: .removalIndeterminate(target.location), failureReason: normalizedError(error)
                ))
            }
            let qName = ".plainsong-cleanup-\(UUID().uuidString).tmp"
            func fail(_ reason: WorkspaceAnchoredFileSystemError) -> ArtifactQuarantineFailure {
                .init(result: .init(
                    state: state(named: target.name, loc: target.location, expectedID: expectedID),
                    failureReason: reason
                ))
            }
            guard let qLoc = target.location.sibling(named: qName) else { throw fail(.cleanupFailed) }
            do {
                try hooks.check(unlinkCall)
                try chain.validateNamespace()
                try validateArtifact(target.name, expectedID)
                try hooks.check(.renameQuarantinedArtifactAfterValidation)
            } catch { throw fail(normalizedError(error)) }
            guard DarwinFS
                .renameNoFollow(from: parent, target.name, to: parent, qName, flags: UInt32(RENAME_EXCL)) == 0
            else {
                throw fail(.cleanupFailed)
            }
            return (qName, qLoc)
        }

        private func unlinkQuarantined(
            _ qEntry: (name: String, loc: WorkspaceFileSystemLocation), _ target: ArtifactTarget,
            _ expectedID: WorkspaceFileSystemIdentity, _ candidates: [(String, WorkspaceFileSystemLocation)]
        ) -> ArtifactRemovalResult? {
            do {
                try chain.validateNamespace()
                try validateArtifact(qEntry.name, expectedID)
                func verifyFD(_ fd: Int32) throws {
                    func checkID() throws {
                        guard try regularFileMetadata(descriptor: fd).identity == expectedID else {
                            throw WorkspaceAnchoredFileSystemError.namespaceChanged
                        }
                    }
                    try checkID()
                    try hooks.check(.unlinkQuarantinedArtifact)
                    try chain.validateNamespace()
                    try validateArtifact(qEntry.name, expectedID)
                    try checkID()
                    try hooks.check(.unlinkQuarantinedArtifactAfterValidation)
                }
                if let borrowed = target.borrowedFD {
                    try verifyFD(borrowed)
                } else {
                    let opened = try openFile(
                        parentDescriptor: parent, leaf: qEntry.name,
                        flags: O_EVTONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK
                    )
                    try verifyFD(opened.rawValue)
                    opened.close()
                }
            } catch {
                return .init(
                    state: state(candidates: candidates, fallback: qEntry.loc, expectedID: expectedID),
                    failureReason: normalizedError(error)
                )
            }
            guard DarwinFS.unlinkat(parent, qEntry.name) == 0 else {
                return .init(
                    state: state(named: qEntry.name, loc: qEntry.loc, expectedID: expectedID),
                    failureReason: .cleanupFailed
                )
            }
            return nil
        }

        private func verifyRemoved(
            _ qLoc: WorkspaceFileSystemLocation, _ candidates: [(String, WorkspaceFileSystemLocation)],
            _ expectedID: WorkspaceFileSystemIdentity, _ syncCall: InjectedCall
        ) -> ArtifactRemovalResult {
            do {
                try chain.validateNamespace()
                try hooks.check(syncCall)
                try syncDirectory(parent)
                for (name, loc) in candidates {
                    switch observe(name, expectedID) {
                    case .matches: return .init(state: .retained(loc), failureReason: .cleanupFailed)
                    case .missingOrDifferent: continue
                    case let .failed(err): return .init(state: .removalIndeterminate(qLoc), failureReason: err)
                    }
                }
                return .init(state: .none, failureReason: nil)
            } catch {
                return .init(state: .removalIndeterminate(qLoc), failureReason: normalizedError(error))
            }
        }

        private func validateArtifact(_ name: String, _ expectedID: WorkspaceFileSystemIdentity) throws {
            let entry = try entryIdentity(parent, name)
            guard entry.isRegularFile, entry.identity == expectedID else {
                throw WorkspaceAnchoredFileSystemError.namespaceChanged
            }
        }

        private func observe(_ name: String, _ expectedID: WorkspaceFileSystemIdentity) -> ArtifactIdentityObservation {
            do { try chain.validateNamespace() } catch { return .failed(normalizedError(error)) }
            let res = Result { try entryIdentity(parent, name) }
            do { try chain.validateNamespace() } catch { return .failed(normalizedError(error)) }
            return switch res {
            case let .success(entry): entry.isRegularFile && entry.identity == expectedID
                ? .matches
                : .missingOrDifferent
            case let .failure(err): normalizedError(err) == .missing ? .missingOrDifferent :
                .failed(normalizedError(err))
            }
        }
    }
}
