import EditorKitIOS
import SwiftUI
import UIKit

enum IOSShellActionOutcome: Equatable {
    case performed, presentedSheet, unavailable, notFocused, disabled, focusRejected
}

@MainActor
final class IOSShellActionRouter: ObservableObject {
    private static let readOnlyActions: Set<IOSAuthoringActionID> = [
        .find, .nextMatch, .previousMatch, .useSelectionForFind,
    ]
    private let scene: IOSShellSceneState
    init(scene: IOSShellSceneState) {
        self.scene = scene
    }

    var actions: [IOSAuthoringAction] {
        scene.surfaces.authoring?.actions ?? []
    }

    func isEnabled(_ action: IOSAuthoringActionID) -> Bool {
        if !Self.readOnlyActions.contains(action), !scene.chrome.editorCanWrite { return false }
        return scene.surfaces.authoring?.isEnabled(action, snapshot: scene.editorSnapshot) ?? false
    }

    @discardableResult
    func perform(_ action: IOSAuthoringActionID) -> IOSShellActionOutcome {
        if action == .find {
            guard scene.chrome.hasDocument else { return .unavailable }
            scene.present(.findReplace)
            return .presentedSheet
        }
        guard let provider = scene.surfaces.authoring, let editor = scene.currentEditor else { return .unavailable }
        guard let snapshot = scene.editorSnapshot, snapshot.isFocused else { return .notFocused }
        if !Self.readOnlyActions.contains(action), !scene.chrome.editorCanWrite { return .disabled }
        guard provider.isEnabled(action, snapshot: snapshot) else { return .disabled }
        guard scene.claimCommandFocus() else { return .focusRejected }
        provider.perform(action, using: editor)
        return .performed
    }

    @discardableResult func undo() -> IOSShellActionOutcome {
        performEditorMutation { $0.undo() }
    }

    @discardableResult func redo() -> IOSShellActionOutcome {
        performEditorMutation { $0.redo() }
    }

    func presentFrontmatter() {
        presentDocumentSheet(.frontmatter)
    }

    func presentImagePicker() {
        presentDocumentSheet(.imagePicker)
    }

    private func presentDocumentSheet(_ presentation: IOSShellPresentation) {
        if scene.chrome.hasDocument { scene.present(presentation) }
    }

    private func performEditorMutation(_ mutation: (any IOSSourceEditorControlling) -> Void) -> IOSShellActionOutcome {
        guard let editor = scene.currentEditor else { return .unavailable }
        guard let snapshot = scene.editorSnapshot, snapshot.isFocused else { return .notFocused }
        guard snapshot.canWrite, scene.chrome.editorCanWrite else { return .disabled }
        guard scene.claimCommandFocus() else { return .focusRejected }
        mutation(editor)
        return .performed
    }
}

extension EventModifiers {
    init(_ modifiers: IOSKeyboardModifiers) {
        var result: EventModifiers = []
        if modifiers.contains(.command) { result.insert(.command) }
        if modifiers.contains(.shift) { result.insert(.shift) }
        if modifiers.contains(.option) { result.insert(.option) }
        if modifiers.contains(.control) { result.insert(.control) }
        self = result
    }
}

extension IOSAuthoringAction {
    var keyEquivalent: KeyEquivalent? {
        guard let input = keyboardInput, let character = input.first, input.count == 1 else { return nil }
        return KeyEquivalent(character)
    }
}

struct AuthoringShortcutModifier: ViewModifier {
    let action: IOSAuthoringAction
    func body(content: Content) -> some View {
        if let key = action.keyEquivalent {
            content.keyboardShortcut(key, modifiers: EventModifiers(action.keyboardModifiers))
        } else {
            content
        }
    }
}

struct IOSAuthoringShortcutHosts: View {
    enum Group { case formatting, find }
    @ObservedObject var scene: IOSShellSceneState
    @ObservedObject var router: IOSShellActionRouter
    let group: Group

    var body: some View {
        ZStack {
            ForEach(Self.actions(in: group, from: router.actions), id: \.id) { action in
                Button(action.title) { _ = router.perform(action.id) }
                    .disabled(!router.isEnabled(action.id))
                    .accessibilityLabel(action.accessibilityLabel)
                    .modifier(AuthoringShortcutModifier(action: action))
                    .accessibilityHidden(true)
                    .frame(width: 1, height: 1)
            }
        }
        .buttonStyle(.plain)
        .opacity(0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    static func actions(in group: Group, from actions: [IOSAuthoringAction]) -> [IOSAuthoringAction] {
        actions.filter { action in
            guard action.keyEquivalent != nil else { return false }
            switch action.placement {
            case .formatMenu, .toolbarGroup: return group == .formatting
            case .find: return group == .find && action.id != .find
            case .toolbar: return false
            }
        }
    }
}

struct IOSAuthoringToolbarItems: ToolbarContent {
    let scene: IOSShellSceneState
    let router: IOSShellActionRouter

    var body: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarTrailing) {
            Button { scene.saveCurrentDocument() } label: { Label("Save", systemImage: "square.and.arrow.down") }
                .disabled(!scene.chrome.canSave).keyboardShortcut("s", modifiers: .command)
                .accessibilityIdentifier("plainsong.ios.toolbar.save")

            if let export = scene.surfaces.exportDocument {
                Menu {
                    Button("Export as HTML") { export(.html) }.disabled(scene.exportStatus != nil)
                    Button("Export as PDF") { export(.pdf) }.disabled(scene.exportStatus != nil)
                    Button("Print") { export(.print) }.disabled(scene.exportStatus != nil)
                } label: { Label("Export", systemImage: "square.and.arrow.up") }
                    .disabled(!scene.chrome.hasDocument || scene.exportStatus != nil)
                    .accessibilityIdentifier("plainsong.ios.toolbar.export")
            }

            findButton

            Button { scene.presentWorkspaceSearch() } label: {
                Label("Search in Workspace", systemImage: "text.magnifyingglass")
            }
            .disabled(!scene.canSearchWorkspace).keyboardShortcut("f", modifiers: [.command, .shift])
            .accessibilityIdentifier("plainsong.ios.toolbar.workspaceSearch")
            .accessibilityHint("Search Markdown files in the open folder")

            Button { router.presentFrontmatter() } label: { Label("Frontmatter", systemImage: "doc.badge.gearshape") }
                .disabled(!scene.chrome.hasDocument).accessibilityIdentifier("plainsong.ios.toolbar.frontmatter")

            if scene.surfaces.imageInsertion != nil {
                Button { router.presentImagePicker() } label: { Label("Insert Image", systemImage: "photo") }
                    .disabled(!scene.chrome.hasDocument || !scene.chrome.editorCanWrite)
                    .accessibilityIdentifier("plainsong.ios.toolbar.insertImage")
            }
        }
    }

    private var findButton: some View {
        let button = Button { _ = router.perform(.find) } label: { Label("Find", systemImage: "magnifyingglass") }
            .disabled(!scene.chrome.hasDocument).accessibilityIdentifier("plainsong.ios.toolbar.find")
        if let find = router.actions.first(where: { $0.id == .find }), find.keyEquivalent != nil {
            return AnyView(button.modifier(AuthoringShortcutModifier(action: find)))
        }
        return AnyView(button.keyboardShortcut("f", modifiers: .command))
    }
}

struct IOSPaneToggle: View {
    @ObservedObject var scene: IOSShellSceneState

    var body: some View {
        if case let .single(pane) = scene.layout {
            Picker("View", selection: Binding(get: { pane }, set: { scene.showPane($0) })) {
                Text("Source").tag(IOSEditorPane.source)
                Text("Preview").tag(IOSEditorPane.preview)
            }
            .pickerStyle(.segmented).frame(maxWidth: 320).accessibilityIdentifier("plainsong.ios.paneToggle")
            .padding(.horizontal, 14).padding(.bottom, 8).frame(maxWidth: .infinity)
        }
    }
}

struct IOSAuthoringKeyboardBar: View {
    @ObservedObject var scene: IOSShellSceneState
    @ObservedObject var router: IOSShellActionRouter
    @State private var keyboardIsUp = false

    var body: some View {
        HStack(spacing: 0) {
            commands
            if keyboardIsUp {
                Divider().frame(height: 24)
                Button(action: dismissKeyboard) {
                    Label("Hide Keyboard", systemImage: "keyboard.chevron.compact.down")
                }
                .accessibilityIdentifier("plainsong.ios.toolbar.hideKeyboard")
            }
        }
        .labelStyle(.iconOnly).buttonStyle(IOSKeyboardBarButtonStyle())
        .frame(height: 44).background(.bar).overlay(alignment: .top) { Divider() }
        .background { IOSAuthoringShortcutHosts(scene: scene, router: router, group: .formatting) }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { note in
            if isKeyboardEventForThisScene(note) { keyboardIsUp = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { note in
            if isKeyboardEventForThisScene(note) { keyboardIsUp = false }
        }
    }

    private func dismissKeyboard() {
        if let editorView = scene.editorHostView {
            editorView.endEditing(true)
        } else {
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        }
    }

    private func isKeyboardEventForThisScene(_ note: Notification) -> Bool {
        if let local = note.userInfo?[UIResponder.keyboardIsLocalUserInfoKey] as? Bool, !local { return false }
        return scene.editorHostView?.window?.windowScene.map { $0.activationState == .foregroundActive } ?? true
    }

    private var commands: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 2) {
                Button { _ = router.undo() } label: { Label("Undo", systemImage: "arrow.uturn.backward") }
                    .disabled(!scene.chrome.editorFocused || !scene.chrome.editorCanWrite)
                    .keyboardShortcut("z", modifiers: .command).accessibilityIdentifier("plainsong.ios.toolbar.undo")
                Button { _ = router.redo() } label: { Label("Redo", systemImage: "arrow.uturn.forward") }
                    .disabled(!scene.chrome.editorFocused || !scene.chrome.editorCanWrite)
                    .keyboardShortcut("z", modifiers: [.command, .shift])
                    .accessibilityIdentifier("plainsong.ios.toolbar.redo")
                ForEach(primaryActions, id: \.id) { authoringButton($0) }
                ForEach(toolbarGroups) { group in
                    Menu { ForEach(group.actions, id: \.id) { overflowButton($0) } } label: {
                        Label(group.name, systemImage: groupSymbol(group.name))
                    }
                    .accessibilityLabel(group.name)
                }
                if !overflowActions.isEmpty {
                    Menu { ForEach(overflowActions, id: \.id) { overflowButton($0) } } label: {
                        Label("Format", systemImage: "textformat")
                    }
                    .accessibilityIdentifier("plainsong.ios.toolbar.formatMenu")
                }
            }
            .menuStyle(.button).padding(.horizontal, 8)
        }
    }

    private struct ToolbarGroup: Identifiable {
        let name: String
        let actions: [IOSAuthoringAction]
        var id: String {
            name
        }
    }

    private var primaryActions: [IOSAuthoringAction] {
        router.actions.filter { if case .toolbar = $0.placement { true } else { false } }
    }

    private var overflowActions: [IOSAuthoringAction] {
        router.actions.filter { $0.placement == .formatMenu }
    }

    private var toolbarGroups: [ToolbarGroup] {
        var order: [String] = []
        var grouped: [String: [IOSAuthoringAction]] = [:]
        for action in router.actions {
            guard case let .toolbarGroup(name) = action.placement else { continue }
            if grouped[name] == nil { order.append(name) }
            grouped[name, default: []].append(action)
        }
        return order.map { ToolbarGroup(name: $0, actions: grouped[$0] ?? []) }
    }

    private func groupSymbol(_ name: String) -> String {
        switch name {
        case "Heading": "textformat.size"
        case "Code": "chevron.left.forwardslash.chevron.right"
        default: "textformat"
        }
    }

    private func authoringButton(_ action: IOSAuthoringAction) -> some View {
        Button { _ = router.perform(action.id) } label: { Label(action.title, systemImage: symbol(for: action.id)) }
            .disabled(!router.isEnabled(action.id)).accessibilityLabel(action.accessibilityLabel)
            .modifier(AuthoringShortcutModifier(action: action))
    }

    private func symbol(for id: IOSAuthoringActionID) -> String {
        switch id {
        case .bold: "bold"
        case .italic: "italic"
        case .link: "link"
        default: "textformat"
        }
    }

    private func overflowButton(_ action: IOSAuthoringAction) -> some View {
        Button(action.title) { _ = router.perform(action.id) }
            .disabled(!router.isEnabled(action.id)).accessibilityLabel(action.accessibilityLabel)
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
