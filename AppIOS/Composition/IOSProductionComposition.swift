import EditorKitIOS
import Foundation
import MarkdownCore
import PreviewKit
import PreviewKitContracts
import SwiftUI
import SyntaxKit
import UIKit
import WorkspaceCore
import WorkspaceKitIOS

@MainActor final class IOSDocumentReloadRelay {
    private struct Install: Equatable { let docID: IOSDocumentIdentity, bindID: UUID, gen: UInt64 }
    private static let maxRetired = 4096
    private let documents: any IOSDocumentStore, editor: any IOSSourceEditorBinding
    private var inst: Install?, epoch: UInt64 = 0, pending: (IOSDocumentReloadProposal, UInt64)?
    private var retired: Set<UUID> = [], retiredOrder: [UUID] = []
    private var docObs: (any IOSObservation)?, edObs: (any IOSObservation)?, isProcessing = false, activeOpID: UUID?

    init(documents: any IOSDocumentStore, editor: any IOSSourceEditorBinding) {
        self.documents = documents; self.editor = editor
    }

    func attach(documentID: IOSDocumentIdentity, bindingID: UUID, accessGeneration: UInt64) {
        let next = Install(docID: documentID, bindID: bindingID, gen: accessGeneration)
        guard inst != next else { return }; detach(); inst = next; let cap = epoch
        let dTok = documents.observe { [weak self] ev in
            guard let self, cap == epoch, let cur = inst, case let .externalReloadRequested(prop) = ev,
                  prop.capturedRevision.documentID == cur.docID, prop.accessGeneration == cur.gen,
                  prop.operationID != activeOpID, !retired.contains(prop.operationID) else { return }
            if let pending, pending.0.operationID != prop.operationID { retire(pending.0.operationID) }
            pending = (prop, cap); drain()
        }
        guard epoch == cap else { dTok.cancel(); return }; docObs = dTok
        let eTok = editor.observe { [weak self] ev in
            guard let self, cap == epoch, let cur = inst else { return }
            switch ev {
            case let .snapshotChanged(sn):
                if sn.bindingID == cur.bindID, sn.revision.documentID == cur.docID, !sn.hasMarkedText { drain() }
            case let .detached(docID, bID): if docID == cur.docID, bID == cur.bindID { detach() }
            }
        }
        guard epoch == cap else { eTok.cancel(); return }; edObs = eTok
    }

    func detach() {
        epoch &+= 1; inst = nil; if let pending { retire(pending.0.operationID) }
        if let activeOpID { retire(activeOpID) }; pending = nil
        let (oldD, oldE) = (docObs, edObs); docObs = nil; edObs = nil; oldD?.cancel(); oldE?.cancel()
    }

    private func drain() {
        guard !isProcessing else { return }; isProcessing = true; defer { isProcessing = false }
        while let cand = pending {
            pending = nil; let (prop, cap) = cand
            guard cap == epoch, let cur = inst, !retired.contains(prop.operationID) else { continue }
            activeOpID = prop.operationID; defer { activeOpID = nil }
            let sn = editor.captureSnapshot(); guard cap == epoch else { continue }
            if let pending, pending.0.operationID != prop.operationID { retire(prop.operationID); continue }
            let out = applyProposal(prop, sn: sn, cur: cur); guard cap == epoch else { continue }
            if case .deferred = out { if pending == nil { pending = cand } } else { retire(prop.operationID) }
            documents.acknowledgeExternalReload(operationID: prop.operationID, outcome: out)
            if case .deferred = out, pending?.0.operationID == prop.operationID { break }
        }
    }

    private func applyProposal(_ prop: IOSDocumentReloadProposal, sn: IOSSourceEditorSnapshot?,
                               cur: Install) -> IOSDocumentReloadOutcome
    {
        switch (documents as? any IOSDocumentReloadAdmitting)?.reloadAdmission(for: prop) ?? .installable {
        case .held: return .deferred
        case let .refused(why): return .refused(why)
        case .installable:
            guard let sn else { return .refused(.unavailable) }
            guard sn.bindingID == cur.bindID, sn.revision.documentID == cur.docID else {
                return .refused(.documentChanged)
            }
            guard sn.accessGeneration == cur.gen else { return .refused(.accessChanged) }
            guard sn.revision == prop.capturedRevision else { return .refused(.sourceChanged) }
            return editor.installExternalReload(prop)
        }
    }

    private func retire(_ opID: UUID) {
        guard retired.insert(opID).inserted else { return }; retiredOrder.append(opID)
        if retired.count > Self.maxRetired { retired.remove(retiredOrder.removeFirst()) }
    }
}

@MainActor final class IOSTypewriterSync {
    private enum Owner { case editor, preview, none }
    static let ownerDecayNanoseconds: UInt64 = 100_000_000
    private(set) var isEnabled = false
    var scrollPreview: ((Int) -> Void)?, scrollEditor: ((Int) -> Void)?
    private var claimed: Owner = .none, deadline: UInt64 = 0
    private var now: @MainActor () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }

    func setEnabled(_ enabled: Bool, editorLine: Int?) {
        let on = enabled && !isEnabled; isEnabled = enabled
        if on, let ln = editorLine { claim(.editor, ln, scrollPreview) }
    }

    func editorViewportChanged(to ln: Int) {
        if isEnabled, !(claimed == .preview && now() < deadline) { claim(.editor, ln, scrollPreview) }
    }

    func previewScrolled(to ln: Int) {
        if isEnabled, !(claimed == .editor && now() < deadline) { claim(.preview, ln, scrollEditor) }
    }

    func installClockForTesting(_ clock: @escaping @MainActor () -> UInt64) {
        now = clock
    }

    private func claim(_ owner: Owner, _ ln: Int, _ scroll: ((Int) -> Void)?) {
        guard ln > 0 else { return }; claimed = owner; deadline = now() &+ Self.ownerDecayNanoseconds; scroll?(ln)
    }
}

@MainActor struct IOSProductionComposition {
    static var c0: IOSProductionComposition {
        IOSProductionComposition()
    }

    let capabilities = IOSSceneCapabilities(editor: nil, documents: nil, workspace: nil, preview: nil, assets: nil)
    let unavailableMessage = "Development scaffold. Editing and file access await device validation and providers."
    private init() {}

    static func readSearchDocument(_ loc: IOSFileLocation, controller ctrl: IOSDocumentSceneController,
                                   access: IOSWorkspaceAccessService) async throws -> String
    {
        guard ctrl.grantIsCurrent, let gr = ctrl.currentGrant, gr.scope == .directory,
              loc.workspaceID == gr.workspaceID, loc.accessGeneration == gr.accessGeneration
        else { throw IOSWorkspaceFailure.grantChanged }
        let lease = try access.acquireLease(for: gr); defer { lease.release() }
        return try await readSearchDocument(loc, grant: gr, lease: lease, access: access)
    }

    nonisolated static func readSearchDocument(_ loc: IOSFileLocation, grant gr: IOSWorkspaceGrant,
                                               lease: any IOSWorkspaceAccessLease,
                                               access: IOSWorkspaceAccessService) async throws -> String
    {
        guard loc.workspaceID == gr.workspaceID, loc.accessGeneration == gr.accessGeneration
        else { throw IOSWorkspaceFailure.grantChanged }; let data: Data
        do {
            let lim = IOSWorkspaceSearchLimits.maximumFileBytes
            data = try await access.read(loc, lease: lease, operationID: UUID(), maximumByteCount: lim).data
        } catch let fail as IOSWorkspaceFailure where fail == .tooLarge { throw IOSWorkspaceSearchReadError.tooLarge }
        let dec = await Task.detached(priority: .userInitiated) { IOSDocumentTextCodec.decode(data) }.value
        guard let dec else { throw IOSWorkspaceSearchReadError.unsupportedEncoding }; return dec
    }

    static func makeProduction(recoveryDirectory: URL? = nil) throws -> IOSProductionRuntime {
        let acc = IOSWorkspaceAccessFactory.makeProduction(), fm = FileManager.default
        let appSup = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil,
                                create: true)
        let dir = recoveryDirectory ?? appSup.appendingPathComponent("Plainsong/Recovery", isDirectory: true)
        let docs = IOSUIDocumentStore(coordinatedAccess: acc, recoveryDirectory: dir)
        let ed = try IOSSourceEditorController(syntaxTokenizer: MarkdownSyntaxTokenizer())
        let prev = PreviewController(loadImmediately: false, persistentWebsiteData: false); prev.installAssetReader(acc)
        let ctrl = IOSDocumentSceneController(documents: docs, workspace: acc, editor: ed, preview: prev, assets: acc,
                                              admission: .process,
                                              assetContext: { [weak acc] in acc?.previewContext(for: $0) },
                                              openDestinationFolder: {
                                                  try await acc.openDestinationFolder(selectedURL: $0)
                                              })
        let loadRec: @MainActor (UUID) async throws -> IOSRecoveryRecord = { try await docs.loadRecovery(recordID: $0) }
        let recUI = IOSRecoveryController(list: { await docs.recoveryList() }, load: loadRec,
                                          capture: { try ctrl.captureRecoveryRestore($0) },
                                          restore: { try await ctrl.restoreRecovery($0, in: $1, loadRecord: loadRec,
                                                                                    isCurrent: $2) },
                                          discard: { try await docs.discardRecovery(recordID: $0.recordID,
                                                                                    persistedText: $0.source,
                                                                                    liveText: $0.source,
                                                                                    liveVersion: $0.revisionVersion) })
        let need: () throws -> IOSDocumentSceneController = { [weak ctrl] in
            guard let ctrl else { throw IOSDocumentFailure.unavailable }; return ctrl
        }
        let readDoc: @MainActor (IOSFileLocation) async throws -> String = { [weak ctrl, weak acc] loc in
            guard let ctrl, let acc else { throw IOSWorkspaceFailure.grantChanged }
            return try await readSearchDocument(loc, controller: ctrl, access: acc)
        }
        let rt = try IOSProductionRuntime(controller: ctrl, editor: ed, preview: prev,
                                          currentGrant: { [weak ctrl] in
                                              ctrl?.grantIsCurrent == true ? ctrl?.currentGrant : nil
                                          },
                                          refreshWorkspace: { try await need().refreshWorkspace() },
                                          openPickedURL: { try await need().openPickedURL($0, scope: $1) },
                                          shutdown: { [ctrl] in await ctrl.shutdown() }, recovery: recUI,
                                          conflictCopy: IOSConflictCopyCoordinator(controller: ctrl),
                                          readWorkspaceDocument: readDoc)
        wireSurfaces(rt: rt, ctrl: ctrl, acc: acc, recUI: recUI, need: need); return rt
    }

    private static func wireSurfaces(rt: IOSProductionRuntime, ctrl: IOSDocumentSceneController,
                                     acc: IOSWorkspaceAccessService, recUI: IOSRecoveryController,
                                     need: @escaping () throws -> IOSDocumentSceneController)
    {
        let sc = rt.scene
        sc.surfaces.beginWorkspaceSearchSession = { [weak ctrl, weak acc] in
            guard let ctrl, let acc, ctrl.grantIsCurrent, let gr = ctrl.currentGrant, gr.scope == .directory
            else { throw IOSWorkspaceFailure.grantChanged }; let ls = try acc.acquireLease(for: gr)
            return .init(read: { try await readSearchDocument($0, grant: gr, lease: ls, access: acc) },
                         finish: { ls.release() })
        }
        sc.surfaces.reviewCloudVersions = { [weak rt] id in
            rt?.beginCloudVersionReview(); return try await need().reviewVersions(id)
        }
        sc.surfaces.cloudVersionReviewEnded = { [weak rt] in rt?.endCloudVersionReview() }
        sc.surfaces.applyCloudVersion = { [weak sc] id, rev in
            do { try await need().chooseVersion(id, from: rev) } catch is IOSCloudVersionReopenFailure {
                let msg = "Open the document again in Files to continue editing the chosen version. " +
                    "Your earlier text is in Recovered Drafts."
                sc?.showError("Version Saved", msg)
            }
        }
        rt.recentPresentation.install(access: acc, openRecent: {
            try await need().openRecent(recordID: $0, using: acc)
        }, reselectionScope: { [weak ctrl] in ctrl?.currentGrant?.scope ?? .singleFile })
        recUI.onRestored = { [weak sc] in sc?.navigateToDocument() }
        recUI.onPresent = { [weak rt] in rt?.prepareForReadOnlyPresentation() }
        recUI.onDismissed = { [weak rt] in rt?.restoreCommandFocusAfterReadOnlyPresentation() }
        rt.conflictCopy?.onIdle = { [weak rt] in rt?.restoreCommandFocusAfterReadOnlyPresentation() }
        ctrl.onPreviewDocumentOpened = { [weak sc] in sc?.navigateToDocument() }
        ctrl.onNavigationFailure = { [weak sc] in sc?.showError("Link Could Not Be Opened", $0) }
        ctrl.onPreviewUnavailable = { [weak sc] in sc?.showError("Preview Unavailable", $0) }
    }
}

extension IOSProductionRuntime {
    func apply(_ prefs: IOSAppPreferences, colorScheme: ColorScheme) {
        previewThemeName = prefs.previewAppearance.rawValue; systemAppearanceIsDark = colorScheme == .dark
        let (iface, style): (UIUserInterfaceStyle, UIUserInterfaceStyle) = switch prefs.editorAppearance {
        case .system: (.unspecified, systemAppearanceIsDark ? .dark : .light)
        case .light: (.light, .light)
        case .dark: (.dark, .dark)
        }
        editor.applyInterfaceStyle(iface)
        let theme = IOSEditorTheme.reading(appearance: style, pointSize: CGFloat(prefs.editorFontSize),
                                           fontName: prefs.editorFontName, palette: prefs.editorPalette)
        if editor.theme != theme { editor.theme = theme }
        if editor.showsLineNumbers != prefs.showsLineNumbers { editor.showsLineNumbers = prefs.showsLineNumbers }
        typewriterRequested = prefs.typewriterSyncEnabled; applyTypewriter(layout: scene.layout)
        preview.setTheme(prefs.previewAppearance.rawValue); preview.setAllowsRemoteImages(prefs.allowsRemoteImages)
        guard let ctrl = controller as? IOSDocumentSceneController else { return }
        ctrl.preferredNewDocumentExtension = prefs.newFileExtension.rawValue
        if let st = ctrl.documents as? IOSUIDocumentStore {
            st.timing = .init(autosaveDelayNanoseconds: prefs.autosaveDelayNanoseconds,
                              backgroundFlushNanoseconds: st.timing.backgroundFlushNanoseconds)
        }
        if let acc = ctrl.workspace as? IOSWorkspaceAccessService {
            acc.setAssetDirectoryName(prefs.assetDirectoryName)
        }
    }

    func beginExport(_ kind: IOSDocumentExportKind) {
        guard !exporter.isRunning else { return }
        guard let stored = controller.snapshot.document else {
            scene.showError("Couldn't Export", "Open a document before exporting."); return
        }
        let edSnap = editor.captureSnapshot(), docID = stored.revision.documentID
        let doc = (edSnap?.revision.documentID == docID ? edSnap?.document : nil) ?? stored.document
        let ctrl = controller as? IOSDocumentSceneController
        let acc = ctrl.flatMap { sc in
            sc.grantIsCurrent && sc.currentGrant?.scope == .directory ? sc.currentGrant.flatMap(sc.assetContext) : nil
        }
        exporter.onFailure = { [weak scene] in scene?.showError("Couldn't Export", $0) }
        exporter.onNote = { [weak scene] in scene?.showError("Exported with Changes", $0) }
        let src = DocumentTextChange(text: doc.text, version: doc.version, fileKind: doc.fileKind,
                                     fileURL: stored.location.fileURL)
        let theme = IOSExportTheme.resolve(kind: kind, preference: previewThemeName,
                                           systemIsDark: systemAppearanceIsDark)
        exporter.begin(kind, source: src, assetAccess: acc, theme: theme,
                       assetReader: ctrl?.workspace as? IOSWorkspaceAccessService,
                       isCurrent: { [weak self] in self?.controller.snapshot.document?.revision.documentID == docID })
    }
}
