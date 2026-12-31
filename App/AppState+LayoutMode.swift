import AppKit
import Combine
import EditorKit
import MarkdownCore
import SwiftUI

extension AppState {
    var isPreviewVisible: Bool {
        layoutMode.showsPreview
    }

    func requestEditorFocus() {
        storeEditorFocusRequestID(editorFocusRequestID + 1)
    }

    var isExperimentalWYSIWYGAvailable: Bool {
        preferences.experimentalWYSIWYGEnabled && isWYSIWYGMechanismHealthy
    }

    var shouldUseWYSIWYGPresentation: Bool {
        layoutMode.usesWYSIWYGPresentation && isExperimentalWYSIWYGAvailable
    }

    var layoutModeCommandTitle: String {
        switch layoutMode {
        case .sourcePreview:
            "Show Source Only"
        case .sourceOnly:
            isExperimentalWYSIWYGAvailable ? "Show WYSIWYG" : "Show Preview"
        case .wysiwyg:
            "Show Source + Preview"
        }
    }

    func cycleLayoutMode() {
        setLayoutMode(layoutMode.next(isWYSIWYGAvailable: isExperimentalWYSIWYGAvailable))
    }

    func togglePreview() {
        cycleLayoutMode()
    }

    func setLayoutMode(_ requestedMode: EditorLayoutMode) {
        let resolvedMode = resolveLayoutModeForCurrentAvailability(requestedMode)
        // The request was honored as-is (no WYSIWYG downgrade), so any earlier
        // fallback notice is stale — clear it once the user lands where they asked.
        if resolvedMode == requestedMode {
            dismissWYSIWYGFallbackMessage()
        }
        guard layoutMode != resolvedMode else {
            persistLayoutMode(resolvedMode)
            return
        }

        storeLayoutMode(resolvedMode)
        persistLayoutMode(resolvedMode)
    }

    func dismissWYSIWYGFallbackMessage() {
        guard wysiwygFallbackMessage != nil else { return }
        storeWYSIWYGFallbackMessage(nil)
    }

    func handleWYSIWYGMechanismFailure(_ reason: String) {
        guard isWYSIWYGMechanismHealthy else { return }

        storeWYSIWYGMechanismHealthy(false)
        // Health is shared, but each window owns its layout and fallback banner.
        for peer in KeyWindowRouter.shared.peers(of: self) where peer.layoutMode == .wysiwyg {
            peer.recoverFromUnavailableWYSIWYG(reason: reason)
        }
    }

    /// Republishes only the shown session's file URL and kind, which the title, the jump bar and
    /// the `hasOpenDocument` checks (toolbar, inspector, detail, menus) read through `AppState`.
    /// Dirty state and word counts change while typing; the editor, preview, inspector, status
    /// bar and window metadata observe the session themselves.
    func observeCurrentDocument() {
        documentChangeCancellable?.cancel()
        let fileURLChanges = shownSession.$fileURL.dropFirst().map { _ in () }
        let fileKindChanges = shownSession.$fileKind.dropFirst().map { _ in () }
        documentChangeCancellable = fileURLChanges.merge(with: fileKindChanges).sink { [weak self] in
            self?.objectWillChange.send()
        }
    }

    func handlePreferencesChanged() {
        reconcileLayoutModeAvailability()
        objectWillChange.send()
        scheduleAutosave()
    }

    func reconcileLayoutModeAvailability() {
        guard layoutMode == .wysiwyg, !isExperimentalWYSIWYGAvailable else { return }

        let reason = preferences.experimentalWYSIWYGEnabled
            ? "WYSIWYG editor mechanism is unhealthy"
            : "WYSIWYG is turned off in Settings"
        recoverFromUnavailableWYSIWYG(reason: reason)
    }

    private func resolveLayoutModeForCurrentAvailability(_ requestedMode: EditorLayoutMode) -> EditorLayoutMode {
        guard requestedMode == .wysiwyg, !isExperimentalWYSIWYGAvailable else {
            return requestedMode
        }

        let reason = preferences.experimentalWYSIWYGEnabled
            ? "WYSIWYG editor mechanism is unhealthy"
            : "WYSIWYG is turned off in Settings"
        recordWYSIWYGFallback(reason: reason)
        return .sourceOnly
    }

    private func recoverFromUnavailableWYSIWYG(reason: String) {
        recordWYSIWYGFallback(reason: reason)
        guard layoutMode != .sourceOnly else {
            persistLayoutMode(.sourceOnly)
            return
        }

        storeLayoutMode(.sourceOnly)
        persistLayoutMode(.sourceOnly)
    }

    private func recordWYSIWYGFallback(reason: String) {
        let message = "\(reason); falling back to source-only layout without changing source text."
        storeWYSIWYGFallbackMessage(message)
        NSLog("[Plainsong] %@", message)
    }

    private func persistLayoutMode(_ mode: EditorLayoutMode) {
        userDefaults.set(mode.rawValue, forKey: Self.layoutModeDefaultsKey)
    }
}
