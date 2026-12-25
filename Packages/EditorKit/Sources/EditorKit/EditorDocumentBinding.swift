import Foundation
import MarkdownCore
import SwiftUI

/// Opaque identity for one App-owned editor model binding.
public struct EditorDocumentBindingID: Hashable, Sendable {
    private let rawValue: UUID
    public init() {
        rawValue = UUID()
    }
}

/// Opaque identity for one live EditorKit coordinator installation lifetime.
public struct EditorDocumentBindingInstallationID: Hashable, Sendable {
    private let rawValue: UUID
    public init() {
        rawValue = UUID()
    }
}

/// Exact binding/coordinator pair used for idempotent lifecycle ownership.
public struct EditorDocumentBindingInstallation: Hashable, Sendable {
    public let bindingID: EditorDocumentBindingID
    public let installationID: EditorDocumentBindingInstallationID

    public init(bindingID: EditorDocumentBindingID, installationID: EditorDocumentBindingInstallationID) {
        self.bindingID = bindingID
        self.installationID = installationID
    }
}

/// Exact model state on which one installed editor buffer is based (literal UTF-16 equality).
public struct EditorDocumentSourceSnapshot: Equatable, Sendable {
    public let source: String
    public let revision: Int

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
    public let base: EditorDocumentSourceSnapshot
    public let source: String

    public init(
        installation: EditorDocumentBindingInstallation,
        base: EditorDocumentSourceSnapshot,
        source: String
    ) {
        self.installation = installation
        self.base = base
        self.source = source
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.installation == rhs.installation
            && lhs.base == rhs.base
            && ExactSourceText.matches(lhs.source, rhs.source)
    }
}

/// Synchronous publication result returned before EditorKit settles pending input.
public enum EditorDocumentSourcePublicationResult: Equatable, Sendable {
    case accepted(EditorDocumentSourceSnapshot, sourceWasReconciled: Bool)
    case rejected(EditorDocumentSourceSnapshot)
}

/// Exact writer ownership requests emitted before native input is accepted and on release.
public enum EditorDocumentWriterEvent: Equatable, Sendable {
    case activate(EditorDocumentBindingInstallation, from: EditorDocumentSourceSnapshot)
    case release(EditorDocumentBindingInstallation)
}

/// App-owned result of an exact writer ownership request.
public enum EditorDocumentWriterEventResult: Equatable, Sendable {
    case activated(EditorDocumentSourceSnapshot)
    case synchronize(EditorDocumentSourceSnapshot)
    case rejected(EditorDocumentSourceSnapshot)
    case released
    case releaseRejected
}

/// Installation-scoped pending writer work fence.
public enum EditorDocumentPendingSourceEvent: Equatable, Sendable {
    case began(EditorDocumentBindingInstallation)
    case synchronized(EditorDocumentBindingInstallation)
    case abandoned(EditorDocumentBindingInstallation)
}

/// Diagnostic classification for literal whole-source comparisons during writer activation.
public enum EditorDocumentSourceFullComparisonKind: Hashable, Sendable {
    case applicationSource
    case nativeView
}

public typealias EditorDocumentSourceSynchronizer = @MainActor (EditorDocumentSourceSnapshot) -> Bool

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
            EditorDocumentBindingInstallation,
            @escaping EditorDocumentSourceSynchronizer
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

/// Installation lifecycle emitted by the live editor bridge.
public enum EditorDocumentBindingLifecycleEvent: Equatable, Sendable {
    case installed(EditorDocumentBindingInstallation)
    case revoked(EditorDocumentBindingInstallation)
}

/// Tracks the currently installed document binding and snapshot for one coordinator.
@MainActor
struct EditorInstalledDocumentState {
    private var textBinding: Binding<String>
    private var selectionBinding: Binding<NSRange?>
    private var documentBinding: EditorDocumentBindingRegistration?
    private var sourceSnapshot: EditorDocumentSourceSnapshot?
    private(set) var identity: EditorDocumentIdentity?
    private(set) var isInstalled = false
    private var nextCandidateGeneration: UInt64 = 0
    private(set) var preparedCandidateGeneration: UInt64?
    private(set) var installedCandidateGeneration: UInt64?

    init(text: Binding<String>, selection: Binding<NSRange?>) {
        textBinding = text
        selectionBinding = selection
    }

    var text: String {
        get { textBinding.wrappedValue }
        set { textBinding.wrappedValue = newValue }
    }

    var selection: NSRange? {
        get { selectionBinding.wrappedValue }
        set { selectionBinding.wrappedValue = newValue }
    }

    var isPreparedCandidateInstalled: Bool {
        isInstalled && preparedCandidateGeneration == installedCandidateGeneration
    }

    var installedSourceSnapshot: EditorDocumentSourceSnapshot? {
        sourceSnapshot
    }

    var hasSourceContract: Bool {
        documentBinding?.sourceContract != nil
    }

    var installedBindingID: EditorDocumentBindingID? {
        documentBinding?.id
    }

    mutating func prepare(
        text: Binding<String>,
        selection: Binding<NSRange?>,
        documentIdentity: EditorDocumentIdentity?,
        documentBinding: EditorDocumentBindingRegistration?,
        navigationCommand: EditorNavigationCommand?
    ) -> EditorDocumentTransitionCandidate {
        nextCandidateGeneration += 1
        preparedCandidateGeneration = nextCandidateGeneration
        if !isInstalled {
            textBinding = text
            selectionBinding = selection
        }
        let preparedSourceSnapshot = documentBinding?.sourceContract?.snapshot()
        return EditorDocumentTransitionCandidate(
            generation: nextCandidateGeneration,
            sourceText: preparedSourceSnapshot?.source ?? text.wrappedValue,
            sourceSnapshot: preparedSourceSnapshot,
            requestedSelection: selection.wrappedValue,
            navigationCommand: navigationCommand,
            text: text,
            selection: selection,
            documentIdentity: documentIdentity,
            documentBinding: documentBinding
        )
    }

    mutating func install(
        _ candidate: EditorDocumentTransitionCandidate
    ) -> (EditorDocumentInstallation, EditorDocumentBindingTransition) {
        let previousBinding = documentBinding
        textBinding = candidate.text
        selectionBinding = candidate.selection
        identity = candidate.documentIdentity
        documentBinding = candidate.documentBinding
        sourceSnapshot = candidate.sourceSnapshot
        isInstalled = true
        installedCandidateGeneration = candidate.generation
        let bindingChanged = previousBinding?.id != candidate.documentBinding?.id
        return (
            EditorDocumentInstallation(generation: candidate.generation),
            EditorDocumentBindingTransition(
                revoked: bindingChanged ? previousBinding : nil,
                installed: bindingChanged ? candidate.documentBinding : nil
            )
        )
    }

    mutating func revokeDocumentBinding() -> EditorDocumentBindingRegistration? {
        defer { documentBinding = nil; sourceSnapshot = nil }
        return documentBinding
    }

    func requestWriterActivation(installationID: EditorDocumentBindingInstallationID)
        -> EditorDocumentWriterEventResult?
    {
        guard let documentBinding, let contract = documentBinding.sourceContract, let sourceSnapshot else { return nil }
        let installation = EditorDocumentBindingInstallation(
            bindingID: documentBinding.id,
            installationID: installationID
        )
        return contract.writer(.activate(installation, from: sourceSnapshot))
    }

    func publishSource(
        _ source: String,
        installationID: EditorDocumentBindingInstallationID
    ) -> EditorDocumentSourcePublicationResult? {
        guard let documentBinding, let contract = documentBinding.sourceContract, let sourceSnapshot else { return nil }
        let installation = EditorDocumentBindingInstallation(
            bindingID: documentBinding.id,
            installationID: installationID
        )
        return contract.publish(EditorDocumentSourcePublication(
            installation: installation,
            base: sourceSnapshot,
            source: source
        ))
    }

    mutating func acceptSourceSnapshot(_ snapshot: EditorDocumentSourceSnapshot) {
        sourceSnapshot = snapshot
        textBinding.wrappedValue = snapshot.source
    }

    mutating func synchronizeSourceSnapshot(_ snapshot: EditorDocumentSourceSnapshot) {
        sourceSnapshot = snapshot
    }

    mutating func refreshSourceSnapshot() {
        if let snapshot = documentBinding?.sourceContract?.snapshot() { sourceSnapshot = snapshot }
    }

    func currentContractSnapshot() -> EditorDocumentSourceSnapshot? {
        documentBinding?.sourceContract?.snapshot()
    }

    func isSourceRevisionCurrent() -> Bool {
        guard let sourceSnapshot, let currentSnapshot = documentBinding?.sourceContract?.snapshot() else { return true }
        return sourceSnapshot.revision == currentSnapshot.revision
    }

    func canProveCurrentSource(for candidate: EditorDocumentTransitionCandidate) -> Bool {
        guard isInstalled,
              documentBinding?.id == candidate.documentBinding?.id,
              let sourceSnapshot,
              let candidateSnapshot = candidate.sourceSnapshot
        else { return false }
        return sourceSnapshot.revision == candidateSnapshot.revision
    }

    func reportPendingSource(
        _ event: (EditorDocumentBindingInstallation) -> EditorDocumentPendingSourceEvent,
        installationID: EditorDocumentBindingInstallationID
    ) {
        guard let documentBinding, let contract = documentBinding.sourceContract else { return }
        contract.pendingSource(event(EditorDocumentBindingInstallation(
            bindingID: documentBinding.id, installationID: installationID
        )))
    }

    func releaseWriter(installationID: EditorDocumentBindingInstallationID) {
        guard let documentBinding, let contract = documentBinding.sourceContract else { return }
        _ = contract.writer(.release(EditorDocumentBindingInstallation(
            bindingID: documentBinding.id, installationID: installationID
        )))
    }

    func recordFullSourceComparison(_ kind: EditorDocumentSourceFullComparisonKind) {
        documentBinding?.sourceContract?.recordFullSourceComparison(kind)
    }
}
