import EditorKitIOS
import Foundation
import MarkdownCore
import PreviewKit
import SwiftUI
import UIKit
import WorkspaceCore
import WorkspaceKitIOS

extension IOSProductionRuntime {
    func requestPicker(scope: IOSWorkspaceScope) {
        guard !isShutDown, !isShuttingDown, !isOpening, pickerRequest == nil else { return }
        if recentPresentation.redirectPickerUntilDismissed(scope: scope) { return }
        scene.dismissPresentation()
        authoring.linkDraft = nil
        let request = IOSProductionPickerRequest(scope: scope)
        issuedPickerID = request.id
        pickerRequest = request
    }

    /// The sheet is gone; its issuance stays for the delegate's result. A
    /// newer request or a retirement replaces it.
    func pickerPresentationEnded(_ id: UUID) {
        if pickerRequest?.id == id { pickerRequest = nil }
    }

    func retirePicker() {
        pickerRequest = nil
        issuedPickerID = nil
    }

    @discardableResult
    func completePicker(_ request: IOSProductionPickerRequest, urls: [URL]) -> Task<Void, Never>? {
        guard !isShuttingDown, issuedPickerID == request.id else { return nil }
        retirePicker()
        guard urls.count == 1, let url = urls.first, !isOpening else { return nil }
        isOpening = true
        return Task { await performOpen(url, scope: request.scope) }
    }

    func openURL(_ url: URL) async {
        recovery?.dismiss()
        retirePicker()
        showOpenChoices = false
        recentPresentation.cancel()
        retireAuthoringCapture()
        guard !isShutDown, !isShuttingDown else { return }
        if isOpening {
            // Preserve the latest OS delivery while a Recent/picker provider
            // drains. Never run a second grant or writer operation in parallel.
            pendingOpen = (url, .singleFile)
            return
        }
        isOpening = true
        await performOpen(url, scope: .singleFile)
    }

    func requestConflictCopy() {
        guard !isShutDown, !isShuttingDown, !isOpening, pickerRequest == nil,
              recovery?.isPresented != true, !recentPresentation.isActive, let conflictCopy else { return }
        prepareForReadOnlyPresentation()
        // A refused request opens no sheet, so no dismissal would unlock the source.
        if !conflictCopy.requestSaveCopy() { restoreCommandFocusAfterReadOnlyPresentation() }
    }

    var canPresentRecentItems: Bool {
        !isShutDown && !isShuttingDown && !isOpening && pickerRequest == nil && !showOpenChoices &&
            recovery?.isPresented != true && conflictCopy?.draft?.id == nil && conflictCopy?.isSaving != true
    }

    func installSurfaces() {
        scene.surfaces = IOSShellFeatureSurfaces(
            authoring: authoring, imageInsertion: images,
            makeEditorView: { [editor] in $0 === editor ? editor.textView : nil },
            makePreviewView: { [preview] in
                guard $0 === preview else { return nil }
                preview.activate()
                return preview.webView
            },
            makeAuthoringPanel: { [weak self] in self?.authoringPanel($0, context: $1) },
            makeImagePicker: { [weak self] in self?.imagePanel($0) },
            currentGrant: currentGrant, readWorkspaceDocument: readWorkspaceDocument,
            resolveConflictCopy: conflictCopy == nil ? nil : { [weak self] in self?.requestConflictCopy() },
            refreshWorkspace: { [weak self] in
                guard let self else { return }
                Task {
                    do {
                        try await self.refreshWorkspace()
                    } catch is CancellationError {} catch {
                        self.show(error, title: "Couldn't Refresh")
                    }
                }
            },
            openWorkspace: { [weak self] in self?.showOpenChoices = true },
            exportDocument: { [weak self] in self?.beginExport($0) }
        )
    }

    func retireAuthoringCapture() {
        scene.dismissPresentation()
        clearAuthoringCapture()
        hostedContextID = nil
        hostedSheet = nil
    }

    func clearAuthoringCapture() {
        authoring.linkDraft = nil
        authoring.stopObservingFrontmatter()
        authoring.findScheduler.cancel()
        authoring.replaceAllTask?.cancel()
        authoring.replaceAllTask = nil
        authoring.find = IOSFindModel()
    }

    private func performOpen(_ url: URL, scope: IOSWorkspaceScope) async {
        defer {
            isOpening = false
            recentPresentation.presenter?.reload()
        }
        var request = (url: url, scope: scope)
        var firstRequest = true
        while !isShutDown, !isShuttingDown {
            let operation = Task { @MainActor [request] in
                try Task.checkCancellation()
                try await self.openPickedURL(request.url, request.scope)
            }
            do {
                if firstRequest {
                    try await withTaskCancellationHandler {
                        try await operation.value
                    } onCancel: { operation.cancel() }
                } else {
                    try await operation.value
                }
                if pendingOpen == nil, !firstRequest || !Task.isCancelled, !isShuttingDown, !isShutDown,
                   request.scope == .singleFile, controller.snapshot.document != nil { scene.navigateToDocument() }
            } catch is CancellationError {} catch {
                if pendingOpen == nil { show(error, title: "Couldn't Open") }
            }
            guard let next = pendingOpen else { break }
            pendingOpen = nil
            request = next
            firstRequest = false
        }
    }

    private func authoringPanel(_ panel: IOSShellAuthoringPanel, context: IOSShellSheetContext) -> AnyView? {
        guard context.editor === editor else { return nil }
        switch panel {
        case .frontmatter:
            return hostSheet(
                context: context, title: "Frontmatter",
                onDismiss: { [weak self] in self?.clearAuthoringCapture() },
                content: { IOSAuthoringFrontmatterPanel(controller: authoring, editor: editor) }
            )
        case .findReplace:
            return hostSheet(
                context: context, title: "Find and Replace",
                onDismiss: { [weak self] in self?.clearAuthoringCapture() },
                content: {
                    authoring.perform(.find, using: editor)
                    return IOSAuthoringFindBar(controller: authoring, editor: editor)
                }
            )
        }
    }

    private func imagePanel(_ context: IOSShellSheetContext) -> AnyView? {
        guard context.editor === editor, let destination = context.destination,
              let grant = context.grant else { return nil }
        let contextID = ObjectIdentifier(context)
        if hostedContextID == contextID, let hostedSheet { return hostedSheet }
        let session = IOSImageInsertionSession(
            controller: images, editor: editor, destination: destination, grant: grant,
            onRequestDirectoryGrant: { [weak self] in self?.requestPicker(scope: .directory) }
        )
        return hostSheet(
            context: context, title: "Insert Image",
            onDismiss: { session.teardown() },
            content: { IOSImageInsertionView(session: session) }
        )
    }

    private func hostSheet(
        context: IOSShellSheetContext, title: String,
        onDismiss: @escaping () -> Void, content: () -> some View
    ) -> AnyView {
        let contextID = ObjectIdentifier(context)
        if hostedContextID == contextID, let hostedSheet { return hostedSheet }
        _ = scene.claimCommandFocus()
        context.onDismiss { [weak self] in
            onDismiss()
            self?.clearHostedSheet(contextID)
        }
        let view = AnyView(IOSProductionFeatureSheet(title: title, scene: scene) { content() })
        hostedContextID = contextID
        hostedSheet = view
        return view
    }

    private func clearHostedSheet(_ id: ObjectIdentifier) {
        if hostedContextID == id {
            hostedContextID = nil
            hostedSheet = nil
        }
    }

    private func show(_ error: Error, title: String) {
        scene.presentedError = IOSShellError(title: title, message: IOSOperationFeedback.message(for: error))
    }
}

private struct IOSProductionFeatureSheet<Content: View>: View {
    let title: String
    @ObservedObject var scene: IOSShellSceneState
    @ViewBuilder let content: Content

    var body: some View {
        NavigationStack {
            ScrollView { content.padding() }
                .scrollDismissesKeyboard(.interactively)
                .navigationTitle(title)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Done") { scene.dismissPresentation() }.frame(minHeight: 44)
                    }
                }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}
