import AppKit
import MarkdownCore
import SwiftUI

/// Plainsong's source editor abstraction.
///
/// STTextView stays behind this view so App and lower layers never depend on concrete
/// editor library types. The typing hot path moves plain `String` only; styling is
/// lightly debounced, computed off the main thread, and applied in place (project-reference.md §12).
@MainActor
public struct MarkdownEditorView: View {
    @Binding private var text: String
    @State private var styledText: HighlightedText?
    @State private var highlightRevision = 0
    @State private var selections = EditorDocumentSelections()
    @State private var lateEdits = 0
    #if DEBUG
        @StateObject private var debugNavigationProbe = EditorNavigationDebugProbe.shared
    #endif
    @StateObject private var defaultCommandProxy = EditorCommandProxy()
    @StateObject private var highlightScheduler = EditorHighlightScheduler()
    @StateObject private var highlightViewport = EditorHighlightViewport()

    private static let highlightService = MarkdownHighlightService()
    nonisolated static let highlightDebounceNanoseconds: UInt64 = 20_000_000

    private let configuration: EditorHighlightConfiguration
    private let syntaxTheme: MarkdownSyntaxTheme?
    private let showsLineNumbers: Bool
    private let focusRequestID: Int
    private let documentIdentity: EditorDocumentIdentity?
    private let documentBindingID: EditorDocumentBindingID?
    private let onDocumentBindingLifecycle: ((EditorDocumentBindingLifecycleEvent) -> Void)?
    private let documentSourceContract: EditorDocumentSourceContract?
    private let navigationCommand: EditorNavigationCommand?
    private let findMatchHighlight: EditorFindMatchHighlightRequest?
    private let scrollProxy: EditorScrollProxy?
    private let commandProxy: EditorCommandProxy?
    private let completionWorkspace: CompletionWorkspace
    private let imageAssetInserter: EditorImageAssetInserter?
    private let imageAssetContextID: String?
    private let developmentImageThumbnails: EditorImageThumbnailConfiguration?
    private let onWYSIWYGMechanismFailure: ((String) -> Void)?

    public init(
        text: Binding<String>,
        fileKind: FileKind,
        fontName: String = MarkdownSyntaxHighlighter.systemMonospacedFontName,
        fontSize: CGFloat = MarkdownSyntaxHighlighter.defaultFont.pointSize,
        editorTheme: MarkdownEditorTheme = .standard,
        syntaxTheme: MarkdownSyntaxTheme? = nil,
        customTheme: CustomThemeDocument? = nil,
        appearanceID: String = "standard",
        showsLineNumbers: Bool = true,
        focusRequestID: Int = 0,
        documentIdentity: EditorDocumentIdentity? = nil,
        documentBindingID: EditorDocumentBindingID? = nil,
        onDocumentBindingLifecycle: ((EditorDocumentBindingLifecycleEvent) -> Void)? = nil,
        documentSourceContract: EditorDocumentSourceContract? = nil,
        navigationCommand: EditorNavigationCommand? = nil,
        findMatchHighlight: EditorFindMatchHighlightRequest? = nil,
        scrollProxy: EditorScrollProxy? = nil,
        commandProxy: EditorCommandProxy? = nil,
        completionWorkspace: CompletionWorkspace = .empty,
        imageAssetInserter: EditorImageAssetInserter? = nil,
        imageAssetContextID: String? = nil,
        _developmentPresentation developmentPresentation: MarkdownEditorDevelopmentPresentation = .source,
        _developmentImageThumbnails developmentImageThumbnails: EditorImageThumbnailConfiguration? = nil,
        onWYSIWYGMechanismFailure: ((String) -> Void)? = nil
    ) {
        _text = text
        configuration = EditorHighlightConfiguration(
            fileKind: fileKind,
            fontName: fontName,
            fontSize: fontSize,
            editorTheme: editorTheme,
            customTheme: customTheme,
            appearanceID: appearanceID,
            presentation: developmentPresentation
        )
        self.syntaxTheme = syntaxTheme
        self.showsLineNumbers = showsLineNumbers
        self.focusRequestID = focusRequestID
        self.documentIdentity = documentIdentity
        self.documentBindingID = documentBindingID
        self.onDocumentBindingLifecycle = onDocumentBindingLifecycle
        self.documentSourceContract = documentSourceContract
        self.navigationCommand = navigationCommand
        self.findMatchHighlight = findMatchHighlight
        self.scrollProxy = scrollProxy
        self.commandProxy = commandProxy
        self.completionWorkspace = completionWorkspace
        self.imageAssetInserter = imageAssetInserter
        self.imageAssetContextID = imageAssetContextID
        self.developmentImageThumbnails = developmentImageThumbnails
        self.onWYSIWYGMechanismFailure = onWYSIWYGMechanismFailure
    }

    public var body: some View {
        let activeCommandProxy = commandProxy ?? defaultCommandProxy
        // `.task(id:)` used to read the revision here. Keep that dependency so every request
        // still drives the same SwiftUI update, which ends per-edit coordinator state such as
        // `isUserEditing`; the request itself now starts in `scheduleHighlight()`. A view
        // builder needs `let _ =` for a statement that only reads.
        // swiftformat:disable:next redundantLet
        let _ = highlightRevision // swiftlint:disable:this redundant_discardable_let

        MarkdownTextView(
            // Proxy binding: typing no longer publishes through the document model
            // (DocumentSession.text is not @Published), so the editor schedules its
            // own highlight on every user edit here. `onChange(of: text)` below still
            // covers external replacements (file open), which do re-render this view.
            // Schedule immediately even if SwiftUI never observes this write.
            text: Binding(
                get: { text },
                set: { newValue in
                    text = newValue
                    // A composition that ends after a switch edits the document before it. A
                    // request made here would replace the shown document's, so the view asks again.
                    guard highlightScheduler.shownBindingID == documentBindingID else {
                        lateEdits += 1
                        return
                    }
                    scheduleHighlight(localEdit: newValue)
                }
            ),
            styledText: styledText,
            // The view stays while its window switches documents, and a write can arrive after the
            // switch. This binding belongs to the document it was made for.
            selection: Binding(
                get: { selection },
                set: { selections[documentBindingID] = $0 }
            ),
            showsLineNumbers: showsLineNumbers,
            editorTheme: configuration.editorTheme,
            syntaxTheme: syntaxTheme,
            focusRequestID: focusRequestID,
            documentIdentity: documentIdentity,
            documentBindingID: documentBindingID,
            onDocumentBindingLifecycle: onDocumentBindingLifecycle,
            documentSourceContract: documentSourceContract,
            navigationCommand: navigationCommand,
            findMatchHighlight: findMatchHighlight,
            scrollProxy: scrollProxy,
            commandProxy: activeCommandProxy,
            completionWorkspace: completionWorkspace,
            imageAssetInserter: imageAssetInserter,
            imageAssetContextID: imageAssetContextID,
            isWYSIWYGZeroWidthFoldingEnabled: configuration.presentation.enablesInlineFoldReveal,
            imageThumbnailPresentationConfiguration: developmentImageThumbnails,
            onWYSIWYGMechanismFailure: onWYSIWYGMechanismFailure,
            onReconciledSourcePresentationInvalidated: {
                // An edit refused after a switch also belongs to the document before it. The shown
                // document's request stays, and its result still applies at this revision.
                if highlightScheduler.shownBindingID == documentBindingID {
                    scheduleHighlight()
                }
                return highlightRevision
            },
            font: MarkdownSyntaxHighlighter.editorFont(named: configuration.fontName, size: configuration.fontSize),
            onVisibleRangeChange: { range in
                Task { @MainActor in
                    updateVisibleRange(range)
                }
            }
        )
        .onChange(of: text) { _, source in
            // A second revision here would drive another representable update for the same edit.
            // Keep the selection-based fallback and fold reveal sensitive to the latest caret.
            if highlightViewport.visibleRange != nil,
               !configuration.presentation.enablesInlineFoldReveal,
               highlightScheduler.consumeLocalEdit(source, bindingID: documentBindingID)
            {
                return
            }
            scheduleHighlight()
        }
        .onChange(of: configuration) { previous, current in
            highlightScheduler.configuration = current
            if previous.fileKind != current.fileKind {
                activeCommandProxy.update(fileKind: current.fileKind)
            }
            scheduleHighlight()
        }
        .onChange(of: documentIdentity) { _, _ in
            scheduleHighlight()
        }
        .onChange(of: documentBindingID) { _, shown in
            highlightScheduler.shownBindingID = shown
        }
        .onChange(of: lateEdits) { _, _ in
            scheduleHighlight()
        }
        .onChange(of: selection) { _, _ in
            guard configuration.presentation.enablesInlineFoldReveal else { return }
            scheduleHighlight()
        }
        .onAppear {
            highlightScheduler.shownBindingID = documentBindingID
            highlightScheduler.activate()
            highlightScheduler.configuration = configuration
            activeCommandProxy.update(fileKind: configuration.fileKind)
            scheduleHighlight()
        }
        .onDisappear {
            highlightScheduler.cancel()
        }
        #if DEBUG
        .overlay(alignment: .topLeading) {
            Text("Editor navigation selection")
                .font(.system(size: 1))
                .frame(width: 1, height: 1)
                .opacity(0.001)
                .accessibilityElement(children: .ignore)
                .accessibilityIdentifier("plainsong.debug.editor.selectedRange")
                .accessibilityLabel("Editor UTF-16 selection \(debugAppliedSelectionValue)")
        }
        #endif
    }

    #if DEBUG
        private var debugAppliedSelectionValue: String {
            guard let observation = debugNavigationProbe.observation,
                  observation.documentIdentity == documentIdentity
            else {
                return "none"
            }
            return "\(observation.selection.location):\(observation.selection.length)"
        }
    #endif
}

extension MarkdownEditorView {
    private var selection: NSRange? {
        selections[documentBindingID]
    }

    /// Every text/settings change or viewport leaving its padded window bumps the revision and restarts the
    /// debounced request directly, so rapid typing cancels stale visible-range work
    /// before it reaches the parser and the final request always starts. The `@State`
    /// bump still drives the same SwiftUI update as before. Scheduling during IME
    /// composition is safe because `MarkdownTextView` blocks the apply while marked
    /// text exists.
    private func scheduleHighlight(localEdit: String? = nil) {
        highlightViewport.beginRequest(selection: selection)
        highlightRevision += 1
        highlightScheduler.restart(
            revision: highlightRevision, localEdit: localEdit, bindingID: documentBindingID
        ) { revision in
            await applyVisibleHighlight(for: revision)
        }
    }

    private func updateVisibleRange(_ range: NSRange) {
        guard highlightViewport.update(range) else { return }
        scheduleHighlight()
    }

    nonisolated static func waitForHighlightDebounce(
        nanoseconds: UInt64 = highlightDebounceNanoseconds
    ) async -> Bool {
        do {
            try await Task.sleep(nanoseconds: nanoseconds)
        } catch {
            return false
        }

        return !Task.isCancelled
    }

    private func applyVisibleHighlight(for revision: Int) async {
        guard Self.shouldApplyScheduledHighlight(
            revision: revision,
            currentRevision: highlightRevision,
            taskIsCancelled: Task.isCancelled
        ) else {
            return
        }

        let source = text
        let current = highlightScheduler.configuration ?? configuration
        let requestedRange = highlightViewport.requestedRange ?? Self.highlightRequestRange(
            visibleRange: highlightViewport.visibleRange,
            selection: selection
        )
        let highlighted = await Self.highlightService.highlight(
            source,
            fileKind: current.fileKind,
            visibleRange: requestedRange,
            theme: current.editorTheme,
            customTheme: current.customTheme,
            fontName: current.fontName,
            fontSize: current.fontSize,
            developmentPresentation: current.presentation,
            selection: selection
        )

        guard Self.shouldApplyScheduledHighlight(
            revision: revision,
            currentRevision: highlightRevision,
            taskIsCancelled: Task.isCancelled
        ) else {
            return
        }

        highlightViewport.didComplete(range: highlighted.range)
        styledText = HighlightedText(
            revision: revision,
            range: highlighted.range,
            text: highlighted.text,
            foldPlan: highlighted.foldPlan
        )
    }

    nonisolated static func shouldApplyScheduledHighlight(
        revision: Int,
        currentRevision: Int,
        taskIsCancelled: Bool
    ) -> Bool {
        !taskIsCancelled && revision == currentRevision
    }

    nonisolated static func highlightRequestRange(
        visibleRange: NSRange?,
        selection: NSRange?
    ) -> NSRange {
        // Keep the debounced task's MainActor preparation independent of document
        // size. The background highlighter clamps this native viewport/selection
        // request after it has materialized the source as NSString off-main.
        if let visibleRange,
           visibleRange.location != NSNotFound,
           visibleRange.length > 0
        {
            return EditorHighlightViewport.padded(visibleRange)
        }

        let fallbackLength = MarkdownSyntaxParser.visibleHighlightMinimumLength
        let selectionLocation = selection?.location ?? 0
        let anchor = selectionLocation == NSNotFound ? 0 : selectionLocation
        let safeAnchor = min(max(anchor, 0), Int.max - fallbackLength)
        return NSRange(location: safeAnchor, length: fallbackLength)
    }
}

extension MarkdownEditorView {
    /// Historical M1 regex bridge limit retained for regression tests and release notes.
    /// Parser-backed M1.5 highlighting runs off the main actor and does not skip large files.
    nonisolated static var maxComputedHighlightLength: Int {
        200_000
    }

    nonisolated static func shouldComputeHighlight(forLength length: Int) -> Bool {
        length >= 0
    }
}
