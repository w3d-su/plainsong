import EditorKitIOS
import SwiftUI
import UIKit

/// Result of dispatching an action through the scene router. Tests assert on
/// the outcome — a silent no-op and a refused dispatch must be distinguishable.
enum IOSShellActionOutcome: Equatable {
    case performed, presentedSheet, unavailable, notFocused, disabled, focusRejected
}

/// Scene-scoped command routing (handoff 10). One instance per scene; receives
/// toolbar taps and hardware-keyboard shortcuts, and delivers to *this* scene's
/// currently installed editor through 08's `IOSAuthoringActionProviding`.
/// There is no app-global "active editor": a document screen that is not
/// command-focused (backgrounded scene, unfocused surface) drops the action
/// rather than retargeting it to another document — matching the macOS rule
/// that format commands no-op when focus is outside the editor.
@MainActor
final class IOSShellActionRouter: ObservableObject {
    private static let readOnlyActions: Set<IOSAuthoringActionID> = [
        .find, .nextMatch, .previousMatch, .useSelectionForFind,
    ]
    private let scene: IOSShellSceneState
    init(scene: IOSShellSceneState) {
        self.scene = scene
    }

    /// Descriptors vended by 08; empty when the provider is unavailable.
    var actions: [IOSAuthoringAction] {
        scene.surfaces.authoring?.actions ?? []
    }

    /// Toolbar/keyboard enablement, driven by the provider's rule over the
    /// latest observed editor snapshot (nil snapshot → provider decides).
    /// The merged chrome flag vetoes first: a conflicted/unavailable/read-only
    /// document disables every source mutation regardless of snapshot staleness.
    func isEnabled(_ action: IOSAuthoringActionID) -> Bool {
        if !Self.readOnlyActions.contains(action), !scene.chrome.editorCanWrite { return false }
        return scene.surfaces.authoring?.isEnabled(action, snapshot: scene.editorSnapshot) ?? false
    }

    /// Route an authoring action to this scene's current editor.
    ///
    /// Gate order: present-only affordance (`find` opens the sheet) → provider
    /// and editor exist → editor holds command focus (`isFocused`, i.e. the
    /// scene-scoped route, not merely first responder) → provider enablement →
    /// synchronous `setCommandFocus` revalidation against the expected
    /// identity + bindingID. The provider still applies through
    /// `IOSSourceEditorControlling.apply`, which re-checks everything natively.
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

    /// Undo/redo dispatch stays with 04's native implementation; the shell
    /// only gates it on the same focus/write checks a source mutation needs.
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
    /// `keyboardInput` is a single character ("b", "0", "g"); anything else is
    /// not a `KeyEquivalent` and is installed without a shortcut.
    var keyEquivalent: KeyEquivalent? {
        guard let input = keyboardInput, let character = input.first, input.count == 1 else { return nil }
        return KeyEquivalent(character)
    }
}

/// One installer for every placement. Menu rows and find commands use it too;
/// a plain `Button` does not install the descriptor's shortcut.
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

/// Invisible buttons that install the shortcuts of commands with no visible
/// button of their own. Menu rows are not a reliable key-command source, and
/// Find Next, Find Previous and Use Selection have no always-visible control.
/// The hosts are a hidden background: in the navigation bar they were drawn
/// (an iPad showed their titles on top of each other, an iPhone listed them
/// under More).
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

    /// Primary commands install their shortcuts on their own buttons and are
    /// not repeated here.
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

/// Navigation-bar content driven by 08's `IOSAuthoringAction` descriptors:
/// save, export, find, frontmatter and image insertion. Every tap routes
/// through the scene-scoped `IOSShellActionRouter`. Undo/redo, the formatting
/// commands and the hosts for menu-only shortcuts are in `IOSAuthoringKeyboardBar`.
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

/// Source/preview toggle for single-pane (compact or narrow) layouts.
/// Switching panes keeps the editor mounted and detaches a hidden preview.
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

/// Undo/redo, the frequent formatting commands and the Format menus, at the
/// bottom of the document column while the source pane shows. The software
/// keyboard pushes it up, so it sits directly above the keys.
///
/// This is an ordinary view at the bottom of the document column, not
/// `ToolbarItemGroup(placement: .keyboard)`: SwiftUI attaches that placement
/// only to its own text inputs, so with the UIKit editor the group never
/// appeared and its shortcuts were never installed.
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

    /// Frequent commands stay as 44 pt icon buttons. Heading and code commands
    /// stay in menus so the bar does not overflow on iPhone.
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

/// A 44 pt target per control without the bordered chrome of a toolbar.
private struct IOSKeyboardBarButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.body.weight(.medium)).frame(minWidth: 44, minHeight: 44)
            .foregroundStyle(isEnabled ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
            .opacity(configuration.isPressed ? 0.5 : 1).contentShape(Rectangle())
    }
}
