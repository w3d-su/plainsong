import EditorKitIOS
import Foundation
import MarkdownCore
import PreviewKitContracts
import SwiftUI
import UIKit
import WorkspaceCore
import WorkspaceKitIOS

enum IOSEditorPane: Hashable { case source, preview }
enum IOSShellRoute: Hashable { case document }
enum IOSShellAuthoringPanel: Hashable { case frontmatter, findReplace }
struct IOSShellError: Identifiable { let id = UUID(); let title: String, message: String }

enum IOSContentLayout: Equatable {
    case single(IOSEditorPane), sideBySide
    var showsPreview: Bool {
        self != .single(.source)
    }
}

enum IOSShellPresentation: Hashable, Identifiable {
    case frontmatter, findReplace, imagePicker, workspaceSearch
    var id: Self {
        self
    }
}

extension URL {
    var rawPath: String {
        path(percentEncoded: false)
    }
}

extension IOSWorkspaceGrant {
    func sameAs(_ other: Self?) -> Bool {
        other.map { workspaceID == $0.workspaceID && accessGeneration == $0.accessGeneration } ?? false
    }

    func sameRoot(_ other: Self?) -> Bool {
        other.map { sameAs($0) && scope == $0.scope && ExactSourceText.matches(rootURL.rawPath, $0.rootURL.rawPath) }
            ?? false
    }
}

@MainActor final class IOSShellSheetContext {
    let facade: any IOSAppSceneControlling, editor: (any IOSSourceEditorControlling)?
    let presentation: IOSShellPresentation, destination: IOSFileLocation?, grant: IOSWorkspaceGrant?
    private var dismissHandlers: [() -> Void] = []

    init(facade: any IOSAppSceneControlling, editor: (any IOSSourceEditorControlling)?,
         presentation: IOSShellPresentation, destination: IOSFileLocation? = nil, grant: IOSWorkspaceGrant? = nil)
    {
        self.facade = facade; self.editor = editor; self.presentation = presentation
        self.destination = destination; self.grant = grant
    }

    func onDismiss(_ hdl: @escaping () -> Void) {
        dismissHandlers.append(hdl)
    }

    func notifyDismissed() {
        let list = dismissHandlers; dismissHandlers = []; list.forEach { $0() }
    }
}

@MainActor struct IOSShellFeatureSurfaces {
    var authoring: (any IOSAuthoringActionProviding)?, imageInsertion: (any IOSImageInsertionControlling)?
    var makeEditorView: ((any IOSSourceEditorBinding) -> UIView?)?
    var makePreviewView: ((any IOSPreviewControlling) -> UIView?)?
    var makeImagePicker: ((IOSShellSheetContext) -> AnyView?)?, currentGrant: (() -> IOSWorkspaceGrant?)?
    var makeAuthoringPanel: ((IOSShellAuthoringPanel, IOSShellSheetContext) -> AnyView?)?
    var readWorkspaceDocument: (@MainActor (IOSFileLocation) async throws -> String)?
    var beginWorkspaceSearchSession: (@MainActor () throws -> IOSWorkspaceSearchSession)?
    var reviewCloudVersions: ((IOSDocumentIdentity) async throws -> IOSCloudVersionReview)?
    var applyCloudVersion: ((UUID, IOSCloudVersionReview) async throws -> Void)?
    var cloudVersionReviewEnded: (() -> Void)?, resolveConflictCopy: (() -> Void)?, refreshWorkspace: (() -> Void)?
    var openWorkspace: (() -> Void)?, showRecentWorkspaces: (() -> Void)?, reselectUnavailableWorkspace: (() -> Void)?
    var exportDocument: ((IOSDocumentExportKind) -> Void)?
}

enum IOSOperationFeedback {
    private static let fallback = "The operation couldn't finish. Try again or choose another file or folder."
    private static let lost = "Access is no longer available. Choose the file or folder again."
    private static let notReady = "The file isn't available yet. Check its download and connection, then try again."
    private static let retry = "The file provider couldn't finish the operation. " +
        "Your current text is retained. Try again."
    private static let wsMap: [IOSWorkspaceFailure: String] = [
        .permissionDenied: lost, .grantChanged: lost, .outsideGrant: lost, .offline: notReady, .downloading: notReady,
        .unsupportedType: "Choose a Markdown or MDX document.",
        .notFound: "The file could not be found. Choose it again in Files.",
        .readOnly: "This location is read only. Choose a writable location.",
        .alreadyExists: "A file with that name already exists. Choose another name.",
        .requiresDirectoryGrant: "Choose a folder to allow this operation.",
        .invalidPath: "Choose a valid file or folder in Files.",
        .tooLarge: "This file is too large for this operation.", .unavailable: retry, .coordinationFailed: retry,
        .indeterminate: "The file operation couldn't be confirmed. Check the selected location before trying again.",
    ]

    static func message(for error: Error) -> String {
        if let ws = error as? IOSWorkspaceFailure { return wsMap[ws] ?? fallback }
        guard let doc = error as? IOSDocumentFailure else { return fallback }; return docMessage(doc)
    }

    private static func docMessage(_ doc: IOSDocumentFailure) -> String {
        switch doc {
        case let .access(why): wsMap[why] ?? fallback
        case .unavailable: "The document isn't available. Your current text is retained."
        case .documentChanged: "The document or its access changed. Try the operation again."
        case .sourceChanged: "The text changed during the operation. Your current text is retained."
        case .conflict: "The file changed outside this editor. Save a copy of your text or review the disk version."
        case .saveFailed:
            "The file couldn't be saved. Your current text is retained. Try again when its provider is available."
        case .closeFailed: "The current document is still open. Its provider or an external file change prevented a " +
            "safe close. Try again when the provider is available."
        case .recoveryFailed:
            "A recovery draft couldn't be saved. Keep this document open and save your text to a writable location."
        case .indeterminate:
            "The last operation couldn't be confirmed. Check the selected location before trying again."
        }
    }
}

enum IOSShellWorkspaceProjection {
    static func matches(_ lhs: IOSWorkspaceSnapshot?, _ rhs: IOSWorkspaceSnapshot?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): true
        case let (lhs?, rhs?):
            lhs.workspaceID == rhs.workspaceID && lhs.accessGeneration == rhs.accessGeneration
                && (lhs.requestID == rhs.requestID || matches(lhs.entries, rhs.entries))
        default: false
        }
    }

    private static func matches(_ lhs: [IOSWorkspaceEntry], _ rhs: [IOSWorkspaceEntry]) -> Bool {
        lhs.count == rhs.count && zip(lhs, rhs).allSatisfy { lIt, rIt in
            let lLoc = lIt.location, rLoc = rIt.location
            return lIt.id == rIt.id && lIt.kind == rIt.kind && lIt.availability == rIt.availability
                && lLoc.workspaceID == rLoc.workspaceID && lLoc.accessGeneration == rLoc.accessGeneration
                && lLoc.relativePath.utf8.elementsEqual(rLoc.relativePath.utf8)
                && lLoc.fileURL.absoluteString.utf8.elementsEqual(rLoc.fileURL.absoluteString.utf8)
                && lLoc.resourceID == rLoc.resourceID && matches(lIt.children, rIt.children)
        }
    }
}

struct IOSShellChromeSnapshot: Equatable {
    enum Status: Equatable { case noDocument, opening, ready, conflict, unavailable, closed }
    var documentIdentity: IOSDocumentIdentity?, documentTitle = "Untitled", documentKind: FileKind?
    var isDirty = false, isSaving = false, status: Status = .noDocument, hasCloudVersionConflict = false
    var statusDetail: String?, hasWorkspace = false, editorCanWrite = false
    var editorFocused = false, editorHasMarkedText = false, sceneUnavailableReason: String?, statistics: TextStatistics?

    init(scene: IOSAppSceneSnapshot, editor: IOSSourceEditorSnapshot?) {
        sceneUnavailableReason = scene.unavailableReason; hasWorkspace = scene.workspace != nil
        editorFocused = editor?.isFocused ?? false; editorHasMarkedText = editor?.hasMarkedText ?? false
        let state: IOSDocumentState?, noDoc: Bool
        if let stored = scene.document {
            let edOK = editor?.revision.documentID == stored.revision.documentID ? editor : nil
            statistics = edOK.map { $0.document.availableStatistics ?? ($0.revision == stored.revision
                    ? stored.document.availableStatistics : nil) } ?? stored.document.availableStatistics
            documentIdentity = stored.revision.documentID; documentKind = stored.document.fileKind
            isDirty = stored.document.isDirty; editorCanWrite = stored.state.canWrite && (editor?.canWrite ?? true)
            documentTitle = stored.location.relativePath.split(separator: "/").last.map(String.init)
                ?? stored.document.fileURL?.lastPathComponent ?? "Untitled"; state = stored.state; noDoc = false
        } else { state = scene.documentState; noDoc = true }
        switch state {
        case .opening: status = .opening
        case .ready: status = noDoc ? .noDocument : .ready
        case .saving: status = noDoc ? .noDocument : .ready; isSaving = !noDoc
        case let .conflict(_, rec):
            status = .conflict; statusDetail = rec == nil ? "The file changed outside this editor."
                : "The file changed outside this editor. A recovery copy of your edits was saved."
        case let .unavailable(_, why):
            status = .unavailable; hasCloudVersionConflict = why == .conflict
            statusDetail = hasCloudVersionConflict
                ? "iCloud has conflicting versions. Review the versions and choose which one to keep."
                : IOSOperationFeedback.message(for: why)
        case .closed: status = .closed
        case nil: status = .noDocument
        }
    }

    var hasDocument: Bool {
        status != .noDocument && status != .closed
    }

    var canSave: Bool {
        status == .ready && isDirty && editorCanWrite
    }
}

@MainActor func iosIconBtn(_ title: String, _ icon: String, _ id: String, action: @escaping () -> Void) -> some View {
    Button(action: action) { Label(title, systemImage: icon) }.iosID(id)
}

@MainActor @ViewBuilder func iosBtn(_ title: String, prominent: Bool = false, fill: Bool = false,
                                    _ action: @escaping () -> Void) -> some View
{
    let base = Button(title, action: action).frame(maxWidth: fill ? .infinity : nil, minHeight: 44)
    if prominent { base.buttonStyle(.borderedProminent) } else { base.buttonStyle(.bordered) }
}

@MainActor func iosCasePicker(_ sel: Binding<TextSearchCaseSensitivity>, _ label: String) -> some View {
    Picker("Case", selection: sel) {
        Text("Smart").tag(TextSearchCaseSensitivity.smart); Text("Sensitive").tag(TextSearchCaseSensitivity.sensitive)
        Text("Insensitive").tag(TextSearchCaseSensitivity.insensitive)
    }.pickerStyle(.segmented).accessibilityLabel(label)
}

extension View {
    func iosID(_ suffix: String) -> some View {
        accessibilityIdentifier("plainsong.ios.\(suffix)")
    }

    func iosMuted(_ font: Font = .caption) -> some View {
        self.font(font).foregroundStyle(.secondary)
    }

    func iosWrap() -> some View {
        fixedSize(horizontal: false, vertical: true)
    }

    func iosPlainField() -> some View {
        textFieldStyle(.roundedBorder).textInputAutocapitalization(.never).autocorrectionDisabled()
    }

    func iosToolbarDone(_ title: String = "Done", disabled: Bool = false, action: @escaping () -> Void) -> some View {
        toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(title, action: action).frame(minHeight: 44).disabled(disabled)
            }
        }
    }

    func iosOKAlert(title: String, message: String?, isPresented: Binding<Bool>,
                    onDismiss: @escaping () -> Void) -> some View
    {
        alert(title, isPresented: isPresented, presenting: message) { _ in
            Button("OK", role: .cancel, action: onDismiss)
        } message: { Text($0) }
    }

    @ViewBuilder func iosShortcut(for act: IOSAuthoringAction) -> some View {
        if let key = act.keyEquivalent {
            keyboardShortcut(key, modifiers: EventModifiers(act.keyboardModifiers))
        } else { self }
    }
}

extension EventModifiers {
    init(_ mods: IOSKeyboardModifiers) {
        self = [mods.contains(.command) ? .command : [], mods.contains(.shift) ? .shift : [],
                mods.contains(.option) ? .option : [], mods.contains(.control) ? .control : []]
    }
}

extension IOSAuthoringAction {
    var keyEquivalent: KeyEquivalent? {
        guard let inp = keyboardInput, let ch = inp.first, inp.count == 1 else { return nil }; return KeyEquivalent(ch)
    }
}

struct IOSAuthoringShortcutHosts: View {
    enum Group { case formatting, find }
    @ObservedObject var scene: IOSShellSceneState
    @ObservedObject var router: IOSShellActionRouter
    let group: Group

    var body: some View {
        let items = router.actions.filter {
            $0.keyEquivalent != nil && (group == .find
                ? ($0.placement == .find && $0.id != .find) : ($0.placement != .toolbar && $0.placement != .find))
        }
        ZStack {
            ForEach(items, id: \.id) { act in
                Button(act.title) { _ = router.perform(act.id) }.disabled(!router.isEnabled(act.id))
                    .accessibilityLabel(act.accessibilityLabel).iosShortcut(for: act)
                    .accessibilityHidden(true).frame(width: 1, height: 1)
            }
        }.buttonStyle(.plain).opacity(0).allowsHitTesting(false).accessibilityHidden(true)
    }
}

struct IOSAuthoringToolbarItems: ToolbarContent {
    let scene: IOSShellSceneState, router: IOSShellActionRouter

    var body: some ToolbarContent {
        let fa = router.actions.first { $0.id == .find }, fKey = fa?.keyEquivalent ?? "f"
        let fMods: EventModifiers = fa?.keyEquivalent == nil ? .command : .init(fa!.keyboardModifiers)
        let has = scene.chrome.hasDocument, expBusy = scene.exportStatus != nil
        ToolbarItemGroup(placement: .topBarTrailing) {
            iosIconBtn("Save", "square.and.arrow.down", "toolbar.save") { scene.saveCurrentDocument() }
                .disabled(!scene.chrome.canSave).keyboardShortcut("s", modifiers: .command)
            if let exp = scene.surfaces.exportDocument {
                Menu {
                    Button("Export as HTML") { exp(.html) }; Button("Export as PDF") { exp(.pdf) }
                    Button("Print") { exp(.print) }
                } label: { Label("Export", systemImage: "square.and.arrow.up") }
                    .disabled(!has || expBusy).iosID("toolbar.export")
            }
            iosIconBtn("Find", "magnifyingglass", "toolbar.find") { _ = router.perform(.find) }
                .disabled(!has).keyboardShortcut(fKey, modifiers: fMods)
            iosIconBtn("Search in Workspace", "text.magnifyingglass", "toolbar.workspaceSearch") {
                scene.presentWorkspaceSearch()
            }.disabled(!scene.canSearchWorkspace).keyboardShortcut("f", modifiers: [.command, .shift])
                .accessibilityHint("Search Markdown files in the open folder")
            iosIconBtn("Frontmatter", "doc.badge.gearshape", "toolbar.frontmatter") {
                if has { scene.present(.frontmatter) }
            }
            .disabled(!has)
            if scene.surfaces.imageInsertion != nil {
                iosIconBtn("Insert Image", "photo", "toolbar.insertImage") { if has { scene.present(.imagePicker) } }
                    .disabled(!has || !scene.chrome.editorCanWrite)
            }
        }
    }
}

struct IOSAuthoringKeyboardBar: View {
    @ObservedObject var scene: IOSShellSceneState
    @ObservedObject var router: IOSShellActionRouter
    @State private var keyboardIsUp = false

    var body: some View {
        let primary = router.actions.filter { $0.placement == .toolbar }
        let overflow = router.actions.filter { $0.placement == .formatMenu }
        let canEdit = scene.chrome.editorFocused && scene.chrome.editorCanWrite
        let groups = router.actions.reduce(into: [(String, [IOSAuthoringAction])]()) { acc, act in
            guard case let .toolbarGroup(name) = act.placement else { return }
            if let idx = acc.firstIndex(where: { $0.0 == name }) { acc[idx].1.append(act) } else {
                acc.append((name, [act]))
            }
        }
        let item = { (act: IOSAuthoringAction) in
            Button(act.title) { _ = router.perform(act.id) }
                .disabled(!router.isEnabled(act.id)).accessibilityLabel(act.accessibilityLabel)
        }
        let isLocal: (Notification) -> Bool = { note in
            if let loc = note.userInfo?[UIResponder.keyboardIsLocalUserInfoKey] as? Bool, !loc { return false }
            return scene.editorHostView?.window?.windowScene.map { $0.activationState == .foregroundActive } ?? true
        }
        let nc = NotificationCenter.default
        return HStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    iosIconBtn("Undo", "arrow.uturn.backward", "toolbar.undo") { _ = router.undo() }
                        .disabled(!canEdit).keyboardShortcut("z", modifiers: .command)
                    iosIconBtn("Redo", "arrow.uturn.forward", "toolbar.redo") { _ = router.redo() }
                        .disabled(!canEdit).keyboardShortcut("z", modifiers: [.command, .shift])
                    ForEach(primary, id: \.id) { act in
                        let sym = act.id == .bold ? "bold"
                            : (act.id == .italic ? "italic" : (act.id == .link ? "link" : "textformat"))
                        Button { _ = router.perform(act.id) } label: { Label(act.title, systemImage: sym) }
                            .disabled(!router.isEnabled(act.id)).accessibilityLabel(act.accessibilityLabel)
                            .iosShortcut(for: act)
                    }
                    ForEach(groups, id: \.0) { name, acts in
                        let sym = name == "Heading" ? "textformat.size"
                            : (name == "Code" ? "chevron.left.forwardslash.chevron.right" : "textformat")
                        Menu { ForEach(acts, id: \.id) { item($0) } } label: { Label(name, systemImage: sym) }
                            .accessibilityLabel(name)
                    }
                    if !overflow.isEmpty {
                        Menu { ForEach(overflow, id: \.id) { item($0) } }
                            label: { Label("Format", systemImage: "textformat") }.iosID("toolbar.formatMenu")
                    }
                }.menuStyle(.button).padding(.horizontal, 8)
            }
            if keyboardIsUp {
                Divider().frame(height: 24)
                iosIconBtn("Hide Keyboard", "keyboard.chevron.compact.down", "toolbar.hideKeyboard") {
                    if let vw = scene.editorHostView { vw.endEditing(true) } else {
                        let sel = #selector(UIResponder.resignFirstResponder)
                        UIApplication.shared.sendAction(sel, to: nil, from: nil, for: nil)
                    }
                }
            }
        }.labelStyle(.iconOnly).buttonStyle(IOSKeyboardBarButtonStyle())
            .frame(height: 44).background(.bar).overlay(alignment: .top) { Divider() }
            .background { IOSAuthoringShortcutHosts(scene: scene, router: router, group: .formatting) }
            .onReceive(nc.publisher(for: UIResponder.keyboardWillShowNotification)) {
                if isLocal($0) { keyboardIsUp = true }
            }
            .onReceive(nc.publisher(for: UIResponder.keyboardWillHideNotification)) {
                if isLocal($0) { keyboardIsUp = false }
            }
    }
}

private struct IOSKeyboardBarButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.body.weight(.medium)).frame(minWidth: 44, minHeight: 44)
            .foregroundStyle(isEnabled ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
            .opacity(configuration.isPressed ? 0.5 : 1).contentShape(Rectangle())
    }
}
