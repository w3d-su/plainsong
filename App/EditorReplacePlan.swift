import EditorKit
import Foundation
import MarkdownCore

/// Why App refuses a Replace for the exact focused session.
///
/// One case per `docs/editor-replace-gates.md` §5.6 state, named for the App state that
/// holds it. This is deliberately **not** `canSave`: save-only conditions (an in-flight
/// save, the recovery-store load failure, a missing URL) must not change whether a source
/// edit is allowed, and a future save-only fence must not silently change editability.
enum EditorReplaceAuthorizationRefusal: Equatable, Sendable {
    case notCurrentSession, authoritySuperseded
    case externalObservationPending, externalChangeAwaitingChoice
    case externalResolutionSuspended, externalResolutionInFlight, liveEditorConvergencePending
    case indeterminateWriteQuarantine, workspaceMutationWriteFence, indeterminateWorkspaceMutation
    case detachedRecoveryAuthority, pendingEditorSource
}

/// App's plain, STTextView-free Replace commit decision over one exact session.
enum EditorReplaceAuthorizationDecision: Equatable, Sendable {
    case allowed
    case refused(EditorReplaceAuthorizationRefusal)
}

/// Where App evaluated authorization for one Replace command.
enum EditorReplaceAuthorizationCheckpoint: Equatable, Sendable { case validation, commit }

/// Records what App answered for one command, so a commit-time refusal keeps its reason.
@MainActor
final class EditorReplaceAuthorizationRecord {
    private(set) var checkpoints: [EditorReplaceAuthorizationCheckpoint] = []
    private(set) var refusal: EditorReplaceAuthorizationRefusal?

    func note(_ checkpoint: EditorReplaceAuthorizationCheckpoint, _ decision: EditorReplaceAuthorizationDecision) {
        checkpoints.append(checkpoint)
        if case let .refused(reason) = decision { refusal = reason }
    }
}

/// A stamped single-Replace plan: everything App captured when the command was validated.
///
/// Single Replace plans and delivers in one synchronous turn, so a plan normally lives for
/// one call. Holding it across a turn (as Replace All's off-main preparation does) is safe: the
/// App stamp and the editor stamp fence every later change before any undo group opens.
struct EditorReplacePlan {
    let stamp: EditorReplaceAuthorityStamp
    let editorStamp: EditorReplaceEditorStamp
    let request: EditorReplaceRequest
    weak var session: DocumentSession?
}

/// Why no plan could be made. Nothing was validated against the editor or changed.
enum EditorReplaceIneligibility: Equatable, Sendable { case findBarHidden, replaceRowCollapsed, noFindSession }
enum EditorReplacePlanFailure: Error, Equatable {
    case ineligible(EditorReplaceIneligibility)
    case noKeyWindowEditor(EditorReplaceDeliveryRefusal)
}

/// Where a Replace command came from (`docs/editor-replace-gates.md` §5.1).
///
/// Menus keep Find's key-window responder eligibility for the find-chrome fallback. The bar's
/// own controls (buttons, Return in the replacement field) are unambiguous, like Next /
/// Previous, so they always reach the key window's installed editor — never another window.
enum EditorReplaceInvocation: Equatable { case menu, barControl }

/// Plain result of one App Replace command. No STTextView type crosses it.
enum EditorReplaceCommandResult: Equatable {
    case ineligible(EditorReplaceIneligibility)
    /// The editor, the query field, or the replacement field owns IME marked text. Refused
    /// before authorization, navigation, or any editor work (§5.5); nothing is queued.
    case markedText
    /// App refused, at command validation or at EditorKit's commit-time check.
    case refused(EditorReplaceAuthorizationRefusal)
    /// No installed key-window editor ran the command.
    case notDelivered(EditorReplaceDeliveryRefusal)
    /// The key window's installed editor ran the executor.
    case delivered(EditorReplaceOutcome)
}
