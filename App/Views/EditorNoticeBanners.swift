import AppKit
import SwiftUI

/// Inline notice shown as a floating glass card above the editor.
///
/// Message leads and actions trail (primary action last), so every editor notice reads the
/// same way. The card sits in the layout rather than over the text, so it never hides
/// content.
struct NoticeBar<Actions: View>: View {
    enum Tone {
        case neutral, caution, critical

        var tint: Color {
            switch self {
            case .neutral: .secondary
            case .caution: .orange
            case .critical: .red
            }
        }

        var glassTint: Color? {
            self == .neutral ? nil : tint.opacity(0.18)
        }
    }

    let tone: Tone
    let systemImage: String
    let message: String
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: systemImage)
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(tone.tint)
                .imageScale(.large)
                .accessibilityHidden(true)
            Text(message)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 8) { actions() }
                .controlSize(.small)
                .fixedSize()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .plainsongGlass(tint: tone.glassTint, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 4)
        .accessibilityElement(children: .contain)
    }
}

struct ExternalChangeBanner: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        NoticeBar(tone: .caution, systemImage: "exclamationmark.triangle.fill", message: "This file changed on disk.") {
            Button("Keep Mine") { appState.keepMineForExternallyChangedFile() }
            Button("Reload") { appState.reloadExternallyChangedFile() }
        }
    }
}

struct WYSIWYGFallbackBanner: View {
    @EnvironmentObject private var appState: AppState
    let message: String

    var body: some View {
        NoticeBar(tone: .neutral, systemImage: "wand.and.stars", message: message) {
            Button("Dismiss") { appState.dismissWYSIWYGFallbackMessage() }
        }
    }
}

struct EditorThemeFallbackBanner: View {
    @EnvironmentObject private var appState: AppState
    let message: String

    var body: some View {
        NoticeBar(tone: .caution, systemImage: "paintpalette", message: message) {
            Button("Dismiss") { appState.preferences.dismissEditorThemeFallbackNotice() }
        }
    }
}

struct MissingFileBanner: View {
    @EnvironmentObject private var appState: AppState
    @State private var isConfirmingClose = false
    /// Read when Close is clicked: typing publishes the session, not this view.
    @State private var closeDiscardsEdits = false

    var body: some View {
        NoticeBar(
            tone: .critical, systemImage: "exclamationmark.octagon.fill",
            message: "This file is no longer on disk."
        ) {
            Button("Close") {
                closeDiscardsEdits = appState.missingFileHasEditsBeyondLastDiskText
                isConfirmingClose = true
            }
            Button("Save Copy…") { appState.saveMissingFileCopy() }
        }
        .confirmationDialog(
            "Close “\(missingFileName)” without saving a copy?",
            isPresented: $isConfirmingClose, titleVisibility: .visible
        ) {
            Button("Close Without Saving", role: .destructive) { appState.closeMissingFile() }
            Button("Save Copy…") { appState.saveMissingFileCopy() }
            Button("Cancel", role: .cancel) {}
        } message: {
            if closeDiscardsEdits {
                Text("Your unsaved edits exist only in the editor. Closing discards them.")
            } else {
                Text(
                    "The editor still shows the file's last saved text, which is no longer on disk. " +
                        "Closing discards it."
                )
            }
        }
    }

    private var missingFileName: String {
        appState.windowState.missingFilePrompt?.fileURL.lastPathComponent ?? "this document"
    }
}

struct FileWriteReconciliationBanner: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        NoticeBar(tone: .caution, systemImage: "exclamationmark.shield.fill", message: message) {
            Button("Check Again") { appState.refreshIndeterminateFileWriteReconciliation() }
        }
    }

    private var message: String {
        guard let prompt = appState.windowState.indeterminateFileWriteReconciliationPrompt else {
            return "File reconciliation is required."
        }
        return switch prompt.state {
        case .symbolicLink:
            "Saved state is uncertain and the retained path is now a symbolic link. " +
                "Restore a regular file at that exact path, then check again."
        case .notRegularFile:
            "Saved state is uncertain and the retained path is not a regular file. " +
                "Restore a regular file at that exact path, then check again."
        case .unreadable:
            "Saved state is uncertain and the retained path cannot be read. " +
                "Restore read access at that exact path, then check again."
        }
    }
}

struct WorkspaceMutationRecoveryBanner: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        NoticeBar(tone: .caution, systemImage: "exclamationmark.triangle.fill", message: message) {
            if appState.hasWorkspaceMutationRecoveryLoadFailure {
                Button("Stop Tracking") { appState.stopTrackingWorkspaceMutationRecoveryLoadFailure() }
            } else {
                Button(secondaryActionTitle) { appState.performWorkspaceMutationRecoverySecondaryAction() }
                if appState.registry.workspaceMutationReconciliationPrompt?.operation != .textRecovery {
                    Button("Check Again") { appState.reconcileCurrentWorkspaceMutationRecovery() }
                }
            }
        }
    }

    private var message: String {
        if appState.hasWorkspaceMutationRecoveryLoadFailure {
            return appState.workspaceMutationRecoveryLoadFailureMessage
        }
        guard let prompt = appState.registry.workspaceMutationReconciliationPrompt else {
            return "Workspace item location must be reconciled."
        }
        let name = prompt.sourceURL.lastPathComponent
        return switch prompt.operation {
        case .creation: "The creation result for \(name) is uncertain."
        case .relocation: "The final location of \(name) is uncertain."
        case .trash: "The Trash result for \(name) is uncertain."
        case .textRecovery:
            prompt.secondaryAction == .stopTracking
                ? "The saved copy is safe, but recovery cleanup for \(name) still needs attention."
                : "A recovered editor copy of \(name) is waiting."
        }
    }

    private var secondaryActionTitle: String {
        guard let prompt = appState.registry.workspaceMutationReconciliationPrompt else { return "Stop Tracking" }
        return switch prompt.secondaryAction {
        case .keepEditorCopy: "Keep Editor Copy"
        case .showEditorCopy: prompt.operation == .textRecovery ? "Show Recovery Copy" : "Show Editor Copy"
        case .stopTracking: "Stop Tracking"
        }
    }
}

/// Follows the existing in-window banner pattern; severity is conveyed by words and symbols.
struct ExportHTMLStatusBanner: View {
    @EnvironmentObject private var appState: AppState

    /// Announce each operation start once, then its result/error. Filename preparation must
    /// not repeat the progress announcement. Silent cancellation stays silent.
    @MainActor
    static func announce(
        _ status: ExportHTMLStatus?, previous: ExportHTMLStatus?, post: (@MainActor (String) -> Void)? = nil
    ) {
        let message: String
        switch status {
        case let .exporting(operationID, fileName, product):
            if case let .exporting(previousID, _, _) = previous, previousID == operationID { return }
            message = ExportHTMLAccessibility.progressLabel(fileName: fileName, product: product)
        case let .notice(notice):
            guard status != previous else { return }
            message = notice.accessibilityLabel
        case nil: return
        }
        if let post { post(message) } else {
            NSAccessibility.post(
                element: NSApplication.shared, notification: .announcementRequested,
                userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue]
            )
        }
    }

    var body: some View {
        if let status = appState.windowState.exportHTMLStatus {
            HStack(alignment: .top, spacing: 10) {
                switch status {
                case let .exporting(_, fileName, product):
                    ProgressView().controlSize(.small)
                    Text(product == .print ? "Printing \(fileName)…" : "Exporting \(fileName)…")
                        .accessibilityLabel(ExportHTMLAccessibility.progressLabel(fileName: fileName, product: product))
                        .accessibilityIdentifier(ExportHTMLAccessibility.progress)
                    Spacer()
                    Button("Cancel") { appState.cancelExportHTML() }
                        .accessibilityIdentifier(ExportHTMLAccessibility.cancel)
                case let .notice(notice):
                    Image(systemName: notice.severity.systemImage).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(notice.severity.spokenPrefix): \(notice.title)").bold()
                        Text(notice.message).textSelection(.enabled)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(notice.accessibilityLabel)
                    .accessibilityIdentifier(notice.accessibilityIdentifier)
                    Spacer()
                    if let url = notice.revealURL {
                        Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                            .accessibilityIdentifier(ExportHTMLAccessibility.reveal)
                    }
                    Button("Dismiss") { appState.dismissExportHTMLNotice() }
                        .accessibilityIdentifier(ExportHTMLAccessibility.dismiss)
                }
            }
            .padding(10)
            .background(Color(nsColor: .controlBackgroundColor))
        }
    }
}
