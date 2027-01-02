import AppKit
import Foundation
import MarkdownCore
import os
import SwiftUI
@_exported import SyntaxKit

/// Stable accessibility identifiers exported by EditorKit for app-level focus routing and UI automation.
public enum EditorAccessibility { public static let textViewIdentifier = "plainsong.editor.textView" }

typealias EditorScrollLineIndex = SourceLineIndex
/// Mac compatibility name for the shared parser. AppKit styling stays in EditorKit.
typealias MarkdownSyntaxParser = SyntaxKit.MarkdownSyntaxParser
/// Compatibility name, not a second declaration.
typealias MarkdownSyntaxToken = SyntaxKit.MarkdownSyntaxToken
/// Mac compatibility names for the pure fold model. Presentation stays in EditorKit.
typealias WYSIWYGFoldPlan = SyntaxKit.WYSIWYGFoldPlan
typealias WYSIWYGFoldRegion = SyntaxKit.WYSIWYGFoldRegion
/// Mac compatibility name. Fold presentation attributes stay in EditorKit.
typealias WYSIWYGFoldParser = SyntaxKit.WYSIWYGFoldParser

/// Compatibility alias for `AppTests` (`EditorKeepMineHostedPresentationTests`).
enum ExactUTF16Text {
    static func matches(_ lhs: String, _ rhs: String) -> Bool {
        ExactSourceText.matches(lhs, rhs)
    }
}

/// Thread-safe `NotificationCenter` observer token.
final class NotificationToken: Sendable {
    private struct Box: @unchecked Sendable { let observer: NSObjectProtocol }
    private let token: OSAllocatedUnfairLock<Box?>
    init(_ observer: NSObjectProtocol? = nil) {
        token = OSAllocatedUnfairLock(initialState: observer.map(Box.init))
    }

    deinit { cancel() }

    func set(_ observer: NSObjectProtocol) {
        replace(with: Box(observer: observer))
    }

    func cancel() {
        replace(with: nil)
    }

    private func replace(with next: Box?) {
        if let prev = token.withLock({ cur in
            defer { cur = next }
            return cur })
        {
            NotificationCenter.default.removeObserver(prev.observer)
        }
    }
}

extension NSRange {
    init(_ loc: Int, _ len: Int) {
        self.init(location: loc, length: len)
    }

    func clamped(toLength length: Int) -> NSRange {
        location != NSNotFound ? clipped(toUTF16Length: length) : NSRange(
            0,
            0
        )
    }

    func offset(by delta: Int) -> NSRange {
        NSRange(location + delta, length)
    }

    func intersects(_ other: NSRange) -> Bool {
        NSIntersectionRange(self, other).length > 0
    }

    func containsRange(_ inner: NSRange, requireNonEmpty: Bool = false) -> Bool {
        location != NSNotFound && inner.location != NSNotFound && location >= 0 && length >= 0
            && inner.location >= location && (requireNonEmpty ? inner.length > 0 : inner.length >= 0)
            && inner.location - location <= length - inner.length
    }
}

/// Debounced highlighter output. Equality is by revision so SwiftUI diffing never compares attributed text.
struct HighlightedText: Equatable {
    enum Payload { case runs(MarkdownHighlightResult), attributed(AttributedString) }
    let revision: Int
    let range: NSRange, payload: Payload, foldPlan: WYSIWYGFoldPlan?

    init(revision: Int, result: MarkdownHighlightResult) {
        self.revision = revision
        range = result.range
        payload = .runs(result)
        foldPlan = result.foldPlan
    }

    init(revision: Int, range: NSRange? = nil, text: AttributedString, foldPlan: WYSIWYGFoldPlan? = nil) {
        self.revision = revision
        self.range = range ?? NSRange(0, NSAttributedString(text).length)
        payload = .attributed(text)
        self.foldPlan = foldPlan
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.revision == rhs.revision
    }

    var text: AttributedString {
        switch payload {
        case let .runs(res): res.text
        case let .attributed(attr): attr
        }
    }

    var sourceString: String {
        switch payload {
        case let .runs(res): res.sourceFragment
        case let .attributed(attr): NSAttributedString(attr).string
        }
    }
}

/// Opaque identity for one App-owned editor model binding.
public struct EditorDocumentBindingID: Hashable, Sendable {
    private let rawValue = UUID()
    public init() {}
}

/// Opaque identity for one live EditorKit coordinator installation lifetime.
public struct EditorDocumentBindingInstallationID: Hashable, Sendable {
    private let rawValue = UUID()
    public init() {}
}

/// Exact binding/coordinator pair used for idempotent lifecycle ownership.
public struct EditorDocumentBindingInstallation: Hashable, Sendable {
    public let bindingID: EditorDocumentBindingID, installationID: EditorDocumentBindingInstallationID
    public init(bindingID: EditorDocumentBindingID, installationID: EditorDocumentBindingInstallationID) {
        self.bindingID = bindingID
        self.installationID = installationID
    }
}

/// Exact model state on which one installed editor buffer is based (literal UTF-16 equality).
public struct EditorDocumentSourceSnapshot: Equatable, Sendable {
    public let source: String, revision: Int
    public init(source: String, revision: Int) {
        self.source = source
        self.revision = revision
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.revision == rhs.revision && ExactSourceText.matches(lhs.source, rhs.source)
    }
}

/// One exact whole-source publication from an installed editor coordinator.
public struct EditorDocumentSourcePublication: Equatable, Sendable {
    public let installation: EditorDocumentBindingInstallation
    public let base: EditorDocumentSourceSnapshot, source: String
    public init(installation: EditorDocumentBindingInstallation, base: EditorDocumentSourceSnapshot, source: String) {
        self.installation = installation
        self.base = base
        self.source = source
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.installation == rhs.installation && lhs.base == rhs.base && ExactSourceText.matches(lhs.source, rhs.source)
    }
}

/// Synchronous publication result returned before EditorKit settles pending input.
public enum EditorDocumentSourcePublicationResult: Equatable, Sendable {
    case accepted(EditorDocumentSourceSnapshot, sourceWasReconciled: Bool), rejected(EditorDocumentSourceSnapshot)
}

/// Exact writer ownership requests emitted before native input is accepted and on release.
public enum EditorDocumentWriterEvent: Equatable, Sendable {
    case activate(EditorDocumentBindingInstallation, from: EditorDocumentSourceSnapshot)
    case release(EditorDocumentBindingInstallation)
}

/// App-owned result of an exact writer ownership request.
///
/// EditorKit may return `true` to AppKit's native mutation path only for `activated`.
/// `synchronize` fences a still-live but stale installation and supplies the exact
/// current model snapshot. EditorKit may reacquire before the same native mutation
/// only when the view already contains that literal source; otherwise the event is
/// rejected after the current source is installed for a later retry.
public enum EditorDocumentWriterEventResult: Equatable, Sendable {
    case activated(EditorDocumentSourceSnapshot), synchronize(EditorDocumentSourceSnapshot)
    case rejected(EditorDocumentSourceSnapshot), released, releaseRejected
}

/// Installation-scoped pending writer work.
///
/// This fence covers both native source that is visible in EditorKit but not yet in
/// the model and an authorized asynchronous mutation that may create external side
/// effects before publishing source. `synchronized` is emitted only after every
/// overlapping source or asynchronous mutation lease has settled.
public enum EditorDocumentPendingSourceEvent: Equatable, Sendable {
    case began(EditorDocumentBindingInstallation), synchronized(EditorDocumentBindingInstallation)
    case abandoned(EditorDocumentBindingInstallation)
}

/// Diagnostic classification for literal whole-source comparisons performed while
/// activating an App-backed writer. The current-revision path must not emit either
/// event; comparisons are reserved for exceptional synchronization/recovery paths.
public enum EditorDocumentSourceFullComparisonKind: Hashable, Sendable { case applicationSource, nativeView }
public typealias EditorDocumentSourceSynchronizer = @MainActor (EditorDocumentSourceSnapshot) -> Bool

/// Installation lifecycle emitted by the live editor bridge.
public enum EditorDocumentBindingLifecycleEvent: Equatable, Sendable {
    case installed(EditorDocumentBindingInstallation), revoked(EditorDocumentBindingInstallation)
}

/// App-owned source and ownership callbacks for one editor model binding.
public struct EditorDocumentSourceContract {
    public let bindingID: EditorDocumentBindingID
    let snapshot: () -> EditorDocumentSourceSnapshot
    let lifecycle: (EditorDocumentBindingLifecycleEvent) -> Void
    let writer: (EditorDocumentWriterEvent) -> EditorDocumentWriterEventResult
    let pendingSource: (EditorDocumentPendingSourceEvent) -> Void
    let publish: (EditorDocumentSourcePublication) -> EditorDocumentSourcePublicationResult
    let recordFullSourceComparison: (EditorDocumentSourceFullComparisonKind) -> Void
    let registerSourceSynchronizer: (EditorDocumentBindingInstallation, @escaping EditorDocumentSourceSynchronizer)
        -> Void
    let unregisterSourceSynchronizer: (EditorDocumentBindingInstallation) -> Void

    public init(
        bindingID: EditorDocumentBindingID,
        snapshot: @escaping () -> EditorDocumentSourceSnapshot,
        lifecycle: @escaping (EditorDocumentBindingLifecycleEvent) -> Void,
        writer: @escaping (EditorDocumentWriterEvent) -> EditorDocumentWriterEventResult,
        pendingSource: @escaping (EditorDocumentPendingSourceEvent) -> Void,
        publish: @escaping (EditorDocumentSourcePublication) -> EditorDocumentSourcePublicationResult,
        recordFullSourceComparison: @escaping (EditorDocumentSourceFullComparisonKind) -> Void = { _ in },
        registerSourceSynchronizer: @escaping (
            EditorDocumentBindingInstallation, @escaping EditorDocumentSourceSynchronizer
        ) -> Void = { _, _ in },
        unregisterSourceSynchronizer: @escaping (EditorDocumentBindingInstallation) -> Void = { _ in }
    ) {
        self.bindingID = bindingID
        self.snapshot = snapshot
        self.lifecycle = lifecycle
        self.writer = writer
        self.pendingSource = pendingSource
        self.publish = publish
        self.recordFullSourceComparison = recordFullSourceComparison
        self.registerSourceSynchronizer = registerSourceSynchronizer
        self.unregisterSourceSynchronizer = unregisterSourceSynchronizer
    }
}

@MainActor
struct EditorDocumentTransitionCandidate {
    let generation: UInt64
    var sourceText: String, sourceSnapshot: EditorDocumentSourceSnapshot?, requestedSelection: NSRange?
    let navigationCommand: EditorNavigationCommand?, text: Binding<String>, selection: Binding<NSRange?>
    let documentIdentity: EditorDocumentIdentity?, documentBinding: EditorDocumentBindingRegistration?
}

@MainActor
struct EditorDocumentBindingRegistration {
    let id: EditorDocumentBindingID, lifecycle: (EditorDocumentBindingLifecycleEvent) -> Void
    let sourceContract: EditorDocumentSourceContract?

    init?(
        id: EditorDocumentBindingID?, lifecycle: ((EditorDocumentBindingLifecycleEvent) -> Void)?,
        sourceContract: EditorDocumentSourceContract?
    ) {
        if let sourceContract {
            self.id = sourceContract.bindingID
            self.lifecycle = sourceContract.lifecycle
        } else if let id, let lifecycle {
            self.id = id
            self.lifecycle = lifecycle
        } else { return nil }
        self.sourceContract = sourceContract
    }
}
