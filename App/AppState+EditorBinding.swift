import EditorKit
import Foundation
import MarkdownCore
import SwiftUI

struct AppEditorDocumentBinding {
    let id: EditorBindID, text: Binding<String>
    let onLifecycle: (EditorDocumentBindingLifecycleEvent) -> Void, sourceContract: EditorDocumentSourceContract
}

@MainActor extension AppState {
    var editorInstallationWindows: [EditorBindInst: RegisteredWindowState] {
        get { registry.editorInstallationWindows } _modify { yield &registry.editorInstallationWindows }
    }

    var supersededEditorWriterInstallations: Set<EditorBindInst> {
        get { registry.supersededEditorWriterInstallations }
        _modify { yield &registry.supersededEditorWriterInstallations }
    }

    func editorDocumentBinding(for ses: DocumentSession) -> AppEditorDocumentBinding {
        let reg = registry, bid: EditorBindID
        if let cur = registeredEditorDocumentBindingID(for: ses) { bid = cur } else {
            if let old = reg[ses].bindingID { reg.editorDocumentBindingSessions[old] = nil }
            bid = EditorBindID(); reg[ses].bindingID = bid; reg.editorDocumentBindingSessions[bid] = ses
        }
        let empty = EditorSrcSnap(source: "", revision: -1)
        let life: (EditorDocumentBindingLifecycleEvent) -> Void = { [weak self, weak ses] ev in
            guard let self, let ses else { return }
            switch ev {
            case let .installed(inst): installBinding(inst, ses: ses, bid: bid)
            case let .revoked(inst): revokeBinding(inst, ses: ses, bid: bid)
            }
        }
        let contract = EditorDocumentSourceContract(
            bindingID: bid,
            snapshot: { [weak ses] in ses.map { EditorSrcSnap(source: $0.text, revision: $0.version) } ?? empty },
            lifecycle: life,
            writer: { [weak self, weak ses] in
                guard let self, let ses else { return .rejected(empty) }; return handleWriter($0, ses: ses, bid: bid)
            },
            pendingSource: { [weak self, weak ses] in if let self, let ses { handlePending($0, ses: ses, bid: bid) } },
            publish: { [weak self, weak ses] in
                guard let self, let ses else { return .rejected(empty) }; return publishSource($0, ses: ses, bid: bid)
            },
            recordFullSourceComparison: { [weak self] in
                self?.registry.editorDocumentSourceFullComparisonCounts[$0, default: 0] += 1
            },
            registerSourceSynchronizer: { [weak self, weak ses] inst, snc in
                if let self, let ses { setSourceSync(snc, inst: inst, ses: ses, bid: bid) }
            },
            unregisterSourceSynchronizer: { [weak self, weak ses] inst in
                if let self, let ses { setSourceSync(nil, inst: inst, ses: ses, bid: nil) }
            }
        )
        return AppEditorDocumentBinding(
            id: bid, text: Binding(get: { ses.text }, set: { _ in }), onLifecycle: life, sourceContract: contract
        )
    }

    private func setSourceSync(
        _ snc: EditorDocumentSourceSynchronizer?, inst: EditorBindInst, ses: DocumentSession, bid: EditorBindID?
    ) {
        guard registry.editorBindingInstallations[inst] === ses else { return }
        if let bid { guard inst.bindingID == bid, registeredEditorDocumentBindingID(for: ses) == bid else { return } }
        registry.editorDocumentSourceSynchronizers[inst] = snc; synchronizePendingExternalReloadIfPossible(for: ses)
    }

    private func publishSource(
        _ pub: EditorDocumentSourcePublication, ses: DocumentSession, bid: EditorBindID
    ) -> EditorDocumentSourcePublicationResult {
        let reg = registry, cur = EditorSrcSnap(source: ses.text, revision: ses.version), inst = pub.installation
        guard inst.bindingID == bid, reg.editorBindingInstallations[inst] === ses, reg[ses].writerInstallation == inst,
              isAuth(inst, ses: ses), canPublishEditorSourceDuringExternalResolution(inst, session: ses),
              pub.base.revision <= ses.version else { return .rejected(cur) }
        let rec: Bool
        if pub.base.revision == ses.version { rec = false; applyAuthorizedEditorText(pub.source, to: ses) } else {
            reg.editorDocumentSourceFullComparisonCounts[.applicationSource, default: 0] += 1
            guard let merged = ExactSourceText.reconciling(
                base: pub.base.source,
                current: ses.text,
                proposed: pub.source
            )
            else { return .rejected(cur) }
            rec = true; if !ExactSourceText.matches(merged, ses.text) { applyDocumentText(merged, to: ses) }
        }
        return .accepted(EditorSrcSnap(source: ses.text, revision: ses.version), sourceWasReconciled: rec)
    }

    private func handleWriter(
        _ ev: EditorDocumentWriterEvent, ses: DocumentSession, bid: EditorBindID
    ) -> EditorDocumentWriterEventResult {
        let reg = registry
        switch ev {
        case let .activate(inst, base):
            let cur = EditorSrcSnap(source: ses.text, revision: ses.version)
            let canExt = canPublishEditorSourceDuringExternalResolution(inst, session: ses)
            guard inst.bindingID == bid, !supersededEditorWriterInstallations.contains(inst), isAuth(inst, ses: ses),
                  !isExternalSourceMutationFenced(for: ses) || canExt else { return .rejected(cur) }
            guard base.revision == cur.revision else {
                if reg[ses].writerInstallation == inst, reg.pendingEditorSourceInstallations[inst] == nil {
                    reg[ses].writerInstallation = nil
                }
                return .synchronize(cur)
            }
            if let prev = reg[ses].writerInstallation, prev != inst,
               reg.pendingEditorSourceInstallations[prev] === ses { return .rejected(cur) }
            reg[ses].writerInstallation = inst; assertSingleWin(for: ses); return .activated(cur)
        case let .release(inst):
            guard inst.bindingID == bid, reg[ses].writerInstallation == inst,
                  reg.pendingEditorSourceInstallations[inst] == nil else { return .releaseRejected }
            reg[ses].writerInstallation = nil; return .released
        }
    }

    private func handlePending(_ ev: EditorDocumentPendingSourceEvent, ses: DocumentSession, bid: EditorBindID) {
        let reg = registry
        switch ev {
        case let .began(inst):
            guard inst.bindingID == bid, isAuth(inst, ses: ses), reg[ses].writerInstallation == inst else { return }
            if let cur = reg.pendingEditorSourceInstallations[inst] {
                if cur !== ses { assertionFailure("One exact editor installation cannot defer two sessions") }; return
            }
            reg.pendingEditorSourceInstallations[inst] = ses; cancelAutosave(for: ses)
        case let .synchronized(inst), let .abandoned(inst):
            guard inst.bindingID == bid, reg.pendingEditorSourceInstallations[inst] === ses else { return }
            reg.pendingEditorSourceInstallations[inst] = nil; resolveDeferredExternalChangeIfPossible(for: ses)
            if ses.isDirty, canAutosave(session: ses) { scheduleAutosave(for: ses) }
        }
    }

    private func installBinding(_ inst: EditorBindInst, ses: DocumentSession, bid: EditorBindID) {
        let reg = registry
        guard inst.bindingID == bid, registeredEditorDocumentBindingID(for: ses) == bid,
              isManagedEditorSession(ses) || retirementOwns(bid, ses: ses) else { return }
        if let cur = reg.editorBindingInstallations[inst] {
            if cur !== ses { assertionFailure("One exact editor installation cannot own two sessions") }; return
        }
        editorInstallationWindows[inst] = RegisteredWindowState(window: windowState)
        reg.editorBindingInstallations[inst] = ses
        if shownSession === ses { transferEditorWriterForAdoption(of: ses) } else if reg.isShownByAnyWindow(ses) {
            supersededEditorWriterInstallations.insert(inst)
        }
        if reg[ses].writerInstallation == nil, !supersededEditorWriterInstallations.contains(inst) {
            reg[ses].writerInstallation = inst
        }
        assertSingleWin(for: ses)
        if let url = retiredURL(for: ses), var ret = reg[url].retiredSession {
            ret.bindingIDs.insert(bid); ret.awaitingInstallations.insert(inst); reg[url].retiredSession = ret
        }
        reconcileSessionPolicyAfterEditorLeaseChange()
    }

    private func revokeBinding(_ inst: EditorBindInst, ses: DocumentSession, bid: EditorBindID) {
        let reg = registry; guard inst.bindingID == bid, reg.editorBindingInstallations[inst] === ses else { return }
        let ended = reg.pendingEditorSourceInstallations.removeValue(forKey: inst) === ses
        if reg[ses].writerInstallation == inst { reg[ses].writerInstallation = nil }
        reg.editorDocumentSourceSynchronizers[inst] = nil; reg.editorBindingInstallations[inst] = nil
        editorInstallationWindows[inst] = nil; supersededEditorWriterInstallations.remove(inst)
        if reg[ses].writerInstallation == nil {
            let live = reg.editorBindingInstallations.filter { $0.value === ses }
            if live.keys.allSatisfy(supersededEditorWriterInstallations.contains) {
                let shown = live.compactMap { ins, _ -> (EditorBindInst, ObjectIdentifier)? in
                    guard let win = editorInstallationWindows[ins]?.window, win.shownSession === ses else { return nil }
                    return (ins, ObjectIdentifier(win))
                }
                if Set(shown.map(\.1)).count == 1, let ins = shown.first?.0 {
                    shown.forEach { supersededEditorWriterInstallations.remove($0.0) }
                    reg[ses].writerInstallation = ins; assertSingleWin(for: ses)
                }
            }
        }
        let cold = retiredURL(for: ses).map { !reg.isWarmSession(ses, at: $0) } ?? false
        let scoped = !reg[ses].retainedAuthorityOwners.isEmpty
        if !isEditorDocumentBindingInstalled(bid, session: ses),
           cold || (scoped && !reg.isWarmSession(ses) && (isRetiredEditorSession(ses) || !reg.isShownByAnyWindow(ses)))
        { removeEditorDocumentBindingRegistration(for: ses, bindingID: bid) }
        if let url = retiredURL(for: ses), var ret = reg[url].retiredSession {
            ret.awaitingInstallations.remove(inst); reg[url].retiredSession = ret
        }
        reconcileSessionPolicyAfterEditorLeaseChange(); synchronizePendingExternalReloadIfPossible(for: ses)
        finishRetiredEditorDocumentSessionIfPossible(for: ses)
        releaseRetainedWorkspaceAuthorityIfUnreferenced(for: ses)
        if ended {
            resolveDeferredExternalChangeIfPossible(for: ses)
            if ses.isDirty, canAutosave(session: ses) { scheduleAutosave(for: ses) }
        }
    }

    func isManagedEditorSession(_ ses: DocumentSession) -> Bool {
        if registry.isShownByAnyWindow(ses) { return true }
        guard let url = sessionStateURL(for: ses), !registry[url].isDetached else { return false }
        return registry.isWarmSession(ses, at: url)
    }

    func removeEditorDocumentBindingRegistration(for ses: DocumentSession) {
        if let id = registeredEditorDocumentBindingID(for: ses) {
            removeEditorDocumentBindingRegistration(for: ses, bindingID: id)
        }
    }

    func removeEditorDocumentBindingRegistration(for ses: DocumentSession, bindingID bid: EditorBindID) {
        let reg = registry
        guard reg[ses].bindingID == bid, reg.editorDocumentBindingSessions[bid] === ses else { return }
        reg[ses].bindingID = nil; reg.editorDocumentBindingSessions[bid] = nil
        reg.editorDocumentSourceSynchronizers = reg.editorDocumentSourceSynchronizers.filter { $0.key.bindingID != bid }
        releaseUnreferencedSessionOwnership(for: ses)
    }

    func isRetiredEditorSession(_ ses: DocumentSession) -> Bool {
        registry.table.urls.values.contains { $0.retiredSession?.session === ses }
    }

    func finishRetiredEditorDocumentSessionIfPossible(for ses: DocumentSession) {
        if let url = retiredURL(for: ses) { finishRetiredEditorDocumentSessionIfPossible(url) }
    }

    func finishRetiredEditorDocumentSessionIfPossible(_ url: URL) {
        let reg = registry; guard let ret = reg[url].retiredSession, ret.awaitingInstallations.isEmpty else { return }
        let ses = ret.session, rec = reg[ses], uRec = reg[url]
        if rec.externalDiskInspectionTask != nil || rec.externalReloadTask != nil || rec.indeterminateWrite != nil
            || rec.pendingExternalReloadApplication != nil || uRec.deferredExternalResolution != nil
            || rec.hasIndeterminateMutation || rec.hasMutationWriteFence { cancelAutosave(for: ses); return }
        if uRec.pendingExternalText != nil || uRec.pendingExternalFileVersion != nil || uRec.isDetached {
            cancelAutosave(for: ses); restoreRecoveryPrompt(for: ses); return
        }
        if ses.isDirty {
            do { try save(session: ses) } catch {
                restoreRecoveryPrompt(for: ses); present(error, title: "Could Not Save Retired File"); return
            }
        }
        reg[url].retiredSession = nil; ret.securityScopedAuthorityOwners.forEach { $0.release(ses) }
        if liveEditorDocumentBindingInstallations(for: ses).isEmpty || !isManagedEditorSession(ses) {
            if !isManagedEditorSession(ses) { cancelAutosave(for: ses) }
            removeEditorDocumentBindingRegistration(for: ses)
        }
        let id = ObjectIdentifier(ses), upd = reg[ses]
        guard upd.indeterminateWrite == nil, !upd.hasIndeterminateMutation, !upd.hasMutationWriteFence,
              !reg.isShownByAnyWindow(ses), !reg.isWarmSession(ses, at: url),
              !isRetiredEditorSession(ses) else { return }
        reg[url].lastKnownDiskHash = nil; reg[url].lastKnownDiskModificationDate = nil
        clearExternalChangeConflict(at: url); reg.setDeferredExternalResolution(nil, for: url)
        reg[url].externalResolutionIntentCapture = nil; reg.setDetached(false, for: url)
        reg.cancelExternalReloadTask(for: id); reg.cancelExternalDiskInspectionTask(for: id)
        reg.setPendingExternalReloadApplication(nil, for: id); reg[ses].anchoredFileBinding = nil
        reg[ses].unanchoredOwnershipProof = nil; discardEditorImageAssetDocumentAuthority(for: ses)
        reg.setIndeterminateWrite(nil, for: id); reg[ses].indeterminateWriteContext = nil
        reg.setIndeterminateMutation(false, for: id)
    }

    func liveEditorDocumentBindingInstallations(for ses: DocumentSession) -> Set<EditorBindInst> {
        Set(registry.editorBindingInstallations.compactMap { $0.value === ses ? $0.key : nil })
    }

    func isEditorDocumentBindingInstalled(_ bindingID: EditorBindID, session: DocumentSession) -> Bool {
        registry.editorBindingInstallations.contains { $0.value === session && $0.key.bindingID == bindingID }
    }

    func hasPendingEditorSource(for ses: DocumentSession) -> Bool {
        registry.pendingEditorSourceInstallations.values.contains { $0 === ses }
    }

    func registeredEditorDocumentBindingID(for ses: DocumentSession) -> EditorBindID? {
        let reg = registry; guard let bid = reg[ses].bindingID else { return nil }
        guard reg.editorDocumentBindingSessions[bid] === ses else {
            if reg.editorDocumentBindingSessions[bid] == nil { reg[ses].bindingID = nil }; return nil
        }
        return bid
    }

    func transferEditorWriterForAdoption(of ses: DocumentSession) {
        let reg = registry; var ownLive: [EditorBindInst] = []
        for (inst, owner) in reg.editorBindingInstallations where owner === ses {
            guard let ownerWin = editorInstallationWindows[inst]?.window else { continue }
            if ownerWin === windowState { ownLive.append(inst) } else {
                supersededEditorWriterInstallations.insert(inst)
                if reg[ses].writerInstallation == inst { reg[ses].writerInstallation = nil }
            }
        }
        ownLive.forEach { supersededEditorWriterInstallations.remove($0) }
        if reg[ses].writerInstallation == nil, ownLive.count == 1 { reg[ses].writerInstallation = ownLive[0] }
    }

    private func isAuth(_ inst: EditorBindInst, ses: DocumentSession) -> Bool {
        let sameID = registeredEditorDocumentBindingID(for: ses) == inst.bindingID
        return registry.editorBindingInstallations[inst] === ses && sameID
            && (isManagedEditorSession(ses) || retirementOwns(inst.bindingID, ses: ses))
    }

    private func retirementOwns(_ bid: EditorBindID, ses: DocumentSession) -> Bool {
        registry.table.urls.values.contains {
            $0.retiredSession?.session === ses && $0.retiredSession?.bindingIDs.contains(bid) == true
        }
    }

    private func retiredURL(for ses: DocumentSession) -> URL? {
        let hits = registry.table.urls.compactMap { $0.value.retiredSession?.session === ses ? $0.key : nil }
        guard hits.count <= 1 else {
            assertionFailure("One session cannot have multiple retirement identities"); return nil
        }
        return hits.first
    }

    private func assertSingleWin(for ses: DocumentSession) {
        #if DEBUG
            let wins = Set(registry.editorBindingInstallations.compactMap { inst, owner -> ObjectIdentifier? in
                guard owner === ses, !supersededEditorWriterInstallations.contains(inst),
                      let win = editorInstallationWindows[inst]?.window else { return nil }
                return ObjectIdentifier(win)
            })
            if wins.count > 1 {
                assertionFailure("A session has non-superseded editor installations in \(wins.count) windows")
            }
        #endif
    }
}
