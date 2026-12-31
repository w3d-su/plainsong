import AppKit
@testable import EditorKit
import MarkdownCore
import STTextView
import SwiftUI
import XCTest

@MainActor
enum EditorReplaceBatchSpikeSupport {
    static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    final class Model {
        var source: String
        var savedSource: String
        var revision = 0
        var activeWriterInstallation: EditorDocumentBindingInstallation?
        var writerActivations = 0
        var onWriterActivation: (() -> Void)?
        var onSourceSynchronized: (() -> Void)?
        var publications: [String] = []
        var fullSourceComparisons = 0
        let bindingID = EditorDocumentBindingID()
        /// PR D publication knobs. Defaults keep the R0 accept-and-advance-by-one model.
        var rejectsPublications = false
        var rejectsWriterActivations = false
        var activationResult: EditorDocumentWriterEventResult?
        /// Refuses a publication from any installation but the active writer, as App does.
        var requiresActiveWriter = false
        /// Merges a publication from an older base with the current source, as App does.
        var reconcilesStaleBases = false
        var revisionStep = 1
        /// Accepts a different source than published, as an App reconciliation would.
        var reconcilesPublication: ((String) -> String)?
        /// Called after an accepted publication, as App routes it to Find.
        var onAcceptedPublication: ((EditorDocumentSourceSnapshot) -> Void)?
        /// The coordinator's exact-installation synchronizer, as App retains it for Reload / Keep Mine.
        var sourceSynchronizer: EditorDocumentSourceSynchronizer?

        init(source: String) {
            self.source = source
            savedSource = source
        }

        var isDirty: Bool {
            !ExactSourceText.matches(source, savedSource)
        }

        var snapshot: EditorDocumentSourceSnapshot {
            EditorDocumentSourceSnapshot(source: source, revision: revision)
        }

        func makeContract() -> EditorDocumentSourceContract {
            EditorDocumentSourceContract(
                bindingID: bindingID,
                snapshot: { self.snapshot },
                lifecycle: { _ in },
                writer: { event in
                    switch event {
                    case let .activate(installation, base):
                        if self.rejectsWriterActivations {
                            return .rejected(self.snapshot)
                        }
                        if base.revision != self.revision {
                            return .synchronize(self.snapshot)
                        }
                        self.activeWriterInstallation = installation
                        self.writerActivations += 1
                        self.onWriterActivation?()
                        return self.activationResult ?? .activated(self.snapshot)
                    case .release:
                        if self.requiresActiveWriter { self.activeWriterInstallation = nil }
                        return .released
                    }
                },
                pendingSource: { event in
                    if case .synchronized = event { self.onSourceSynchronized?() }
                },
                publish: { publication in
                    self.publications.append(publication.source)
                    if self.rejectsPublications ||
                        (self.requiresActiveWriter && self.activeWriterInstallation != publication.installation)
                    {
                        return .rejected(self.snapshot)
                    }
                    var reconciled = self.reconcilesPublication?(publication.source)
                    if self.reconcilesStaleBases, publication.base.revision != self.revision {
                        reconciled = ExactSourceText.reconciling(
                            base: publication.base.source, current: self.source, proposed: publication.source
                        )
                        guard reconciled != nil else { return .rejected(self.snapshot) }
                    }
                    self.source = reconciled ?? publication.source
                    self.revision += self.revisionStep
                    let snapshot = self.snapshot
                    self.onAcceptedPublication?(snapshot)
                    return .accepted(snapshot, sourceWasReconciled: reconciled != nil)
                },
                recordFullSourceComparison: { _ in self.fullSourceComparisons += 1 },
                registerSourceSynchronizer: { _, synchronizer in
                    self.sourceSynchronizer = synchronizer
                },
                unregisterSourceSynchronizer: { _ in
                    self.sourceSynchronizer = nil
                }
            )
        }
    }

    struct Fixture {
        let window: NSWindow
        let scrollView: NSScrollView
        let textView: MarkdownSTTextView
        let coordinator: MarkdownTextViewCoordinator
        let model: Model
        let representable: MarkdownTextView
    }

    static func makeFixture(
        source: String,
        selection: NSRange = NSRange(location: 0, length: 0),
        enableWYSIWYG: Bool = false,
        findMatchHighlight: EditorFindMatchHighlightRequest? = nil,
        imageThumbnailConfiguration: EditorImageThumbnailConfiguration? = nil,
        makeWindow: ((NSRect) -> NSWindow)? = nil,
        selectionBinding: Binding<NSRange?>? = nil
    ) throws -> Fixture {
        let model = Model(source: source)
        let contract = model.makeContract()
        let frame = NSRect(x: 0, y: 0, width: 640, height: 240)
        let scrollView = MarkdownSTTextView.scrollableTextView(frame: frame)
        let textView = try XCTUnwrap(scrollView.documentView as? MarkdownSTTextView)
        textView.isEditable = true
        textView.isSelectable = true
        textView.font = MarkdownSyntaxHighlighter.defaultFont
        textView.text = source
        textView.textSelection = selection
        if enableWYSIWYG {
            XCTAssertTrue(textView.setWYSIWYGZeroWidthFoldingEnabled(true))
        }

        let textBinding = Binding(get: { model.source }, set: { model.source = $0 })
        let representable = MarkdownTextView(
            text: textBinding,
            styledText: nil,
            selection: selectionBinding ?? .constant(selection),
            showsLineNumbers: false,
            documentIdentity: EditorDocumentIdentity(rawValue: "replace-r0"),
            documentBindingID: model.bindingID,
            documentSourceContract: contract,
            findMatchHighlight: findMatchHighlight,
            isWYSIWYGZeroWidthFoldingEnabled: enableWYSIWYG,
            imageThumbnailPresentationConfiguration: imageThumbnailConfiguration
        )
        let coordinator = representable.makeCoordinator()
        textView.textDelegate = coordinator
        let window = EditorFindControllerTestSupport.registerWindowForTeardown(
            makeWindow?(frame) ?? NSWindow(
                contentRect: frame,
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
        )
        window.contentView = scrollView
        window.makeKeyAndOrderFront(nil)
        representable.updateRepresentedTextView(scrollView, coordinator: coordinator)
        _ = window.makeFirstResponder(textView)
        textView.undoManager?.removeAllActions()
        return Fixture(
            window: window,
            scrollView: scrollView,
            textView: textView,
            coordinator: coordinator,
            model: model,
            representable: representable
        )
    }

    static func viewText(in textView: STTextView) -> String {
        MarkdownTextView.textStorage(of: textView)?.string ?? textView.text ?? ""
    }

    static func matchRanges(
        in source: String,
        query: String,
        caseSensitivity: TextSearchCaseSensitivity = .sensitive
    ) -> [NSRange] {
        TextSearchEngine.matches(
            in: source,
            query: TextSearchQuery(pattern: query, caseSensitivity: caseSensitivity),
            limit: EditorFindLimits.engineMatchLimit
        ).map(\.range)
    }

    static func applyPresentation(
        _ source: String,
        selection: NSRange,
        revision: Int,
        to textView: STTextView
    ) {
        let highlighted = MarkdownSyntaxHighlighter().highlight(
            source,
            fileKind: .markdown,
            visibleRange: NSRange(location: 0, length: (source as NSString).length),
            developmentPresentation: .inlineFoldReveal,
            selection: selection
        )
        XCTAssertTrue(MarkdownTextView.applyHighlightedText(
            HighlightedText(
                revision: revision,
                range: highlighted.range,
                text: highlighted.text,
                foldPlan: highlighted.foldPlan
            ),
            to: textView
        ))
    }
}
