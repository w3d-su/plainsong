import EditorKitIOS
import Foundation
import MarkdownCore
import WorkspaceCore
import WorkspaceKitIOS

/// Only opaque admission is process-wide for this single-window product. It
/// owns no document, source or grant. A retained discarded scene cannot permit
/// a recreated runtime to race its still-live UIDocument writer.
@MainActor
final class IOSSceneWriterAdmission {
    static let process = IOSSceneWriterAdmission()
    private var value = IOSOpenDocumentAdmission()
    var active: IOSOpenDocumentAdmission.Ticket? {
        value.active
    }

    func begin(documentID: IOSDocumentIdentity)
        -> Result<IOSOpenDocumentAdmission.Ticket, IOSOpenDocumentAdmission.Refusal>
    {
        value.begin(documentID: documentID)
    }

    func end(_ ticket: IOSOpenDocumentAdmission.Ticket) {
        value.end(ticket)
    }
}

extension IOSDocumentSceneController {
    /// True scene disconnection, never a transient sheet disappearance. Keep a
    /// retained writer and its admission if recovery/close cannot safely finish.
    func shutdown(transitionWait: Duration = .seconds(2)) async -> Bool {
        if isDisposed {
            return true
        }
        isShuttingDown = true
        updateEditorAccess()
        let deadline = ContinuousClock.now.advanced(by: transitionWait)
        while transitioning {
            guard ContinuousClock.now < deadline else {
                // A provider may still be draining. Keep its writer admission
                // and observers; scene disconnect must not wait indefinitely.
                isShuttingDown = false
                updateEditorAccess()
                publish()
                return false
            }
            do { try await Task.sleep(nanoseconds: 10_000_000) }
            catch {
                isShuttingDown = false
                updateEditorAccess()
                return false
            }
        }
        _ = await documents.flushForBackground()
        do { try await closeCurrent() }
        catch {
            isShuttingDown = false
            updateEditorAccess()
            return false
        }
        releaseCurrentGrant()
        renderTask?.cancel()
        reloadRelay.detach()
        documentObservation?.cancel()
        workspaceObservation?.cancel()
        editorObservation?.cancel()
        previewObservation?.cancel()
        preview.invalidate()
        isDisposed = true
        return true
    }

    func newDocumentLocation(in parent: IOSFileLocation) throws -> IOSFileLocation {
        guard grantIsCurrent, let grant = currentGrant, grant.scope == .directory,
              parent.workspaceID == grant.workspaceID, parent.accessGeneration == grant.accessGeneration
        else {
            throw IOSDocumentFailure.access(.outsideGrant)
        }
        let rootParent = parent.relativePath.isEmpty &&
            parent.fileURL.path(percentEncoded: false).utf8
            .elementsEqual(grant.rootURL.path(percentEncoded: false).utf8)
        let knownDirectory = Self.flatten(workspaceSnapshot?.entries ?? []).contains {
            guard case .directory = $0.kind, case .available(canWrite: true) = $0.availability else { return false }
            return Self.sameLocation($0.location, parent) &&
                $0.location.fileURL.path(percentEncoded: false).utf8
                .elementsEqual(parent.fileURL.path(percentEncoded: false).utf8)
        }
        guard rootParent || knownDirectory else { throw IOSDocumentFailure.access(.outsideGrant) }
        let occupied = Set(Self.flatten(workspaceSnapshot?.entries ?? []).map { Data($0.location.relativePath.utf8) })
        for index in 1 ... 1000 {
            let ext = preferredNewDocumentExtension == "mdx" ? "mdx" : "md"
            let name = index == 1 ? "Untitled.\(ext)" : "Untitled \(index).\(ext)"
            let relative = parent.relativePath.isEmpty ? name : parent.relativePath + "/" + name
            guard WorkspaceRelativePath(spelling: relative) != nil else { throw IOSWorkspaceFailure.invalidPath }
            if occupied.contains(Data(relative.utf8)) {
                continue
            }
            var path = grant.rootURL.path(percentEncoded: false)
            if !path.hasSuffix("/") {
                path.append("/")
            }
            path.append(relative)
            var components = URLComponents()
            components.scheme = "file"
            components.path = path
            guard let url = components.url else { throw IOSWorkspaceFailure.invalidPath }
            return IOSFileLocation(
                workspaceID: grant.workspaceID, accessGeneration: grant.accessGeneration,
                relativePath: relative, fileURL: url, resourceID: nil
            )
        }
        throw IOSWorkspaceFailure.alreadyExists
    }

    func applyPreviewCheckbox(revision: IOSDocumentRevision, line: Int, checked: Bool) {
        guard !transitioning, grantIsCurrent, !isShuttingDown,
              let capture = editor.captureSnapshot(), capture.revision == revision,
              capture.bindingID == bindingID, capture.canWrite, !capture.hasMarkedText else { return }
        let source = capture.document.text
        guard let marker = MarkdownEditing.previewCheckboxStateRange(in: source, line: line) else { return }
        let current = source[marker] == "x" || source[marker] == "X"
        guard current != checked else { return }
        // Files may replace a focused document while inactive. The tap, not
        // the old document's focus, claims the route for this binding.
        if !capture.isFocused {
            guard canClaimPreviewFocus(),
                  setCommandFocus(true, expected: revision.documentID, bindingID: capture.bindingID) else { return }
        }
        let edit = IOSAuthorizedEdit(
            bindingID: capture.bindingID, baseRevision: capture.revision,
            selectionGeneration: capture.selectionGeneration, accessGeneration: capture.accessGeneration,
            result: MarkdownEditResult(
                replacementRange: NSRange(marker, in: source),
                replacementString: checked ? "x" : " ", newSelection: capture.selection
            ), undoActionName: "Toggle Checkbox"
        )
        _ = editor.apply(edit)
    }
}
