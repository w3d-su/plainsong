import AppKit
import MarkdownCore
import SwiftUI

/// Equatable snapshot of syntax/presentation settings passed into the coordinator so
/// local typing never bounces through SwiftUI `@State`, while theme/font/mode changes
/// immediately schedule a fresh off-main highlight.
struct EditorHighlightConfiguration: Equatable {
    let fileKind: FileKind
    let editorTheme: MarkdownEditorTheme
    let customTheme: CustomThemeDocument?
    let fontName: String
    let fontSize: CGFloat
    let appearanceID: String
    let developmentPresentation: MarkdownEditorDevelopmentPresentation
}

/// Plainsong's source editor abstraction.
///
/// STTextView stays behind this view so App and lower layers never depend on concrete
/// editor library types. The typing hot path moves plain `String` only; styling is
/// debounced off the main thread and applied directly on the coordinator (project-reference.md §12).
@MainActor
public struct MarkdownEditorView: View {
    @Binding private var text: String
    #if DEBUG
        @StateObject private var debugNavigationProbe = EditorNavigationDebugProbe.shared
    #endif
    @StateObject private var defaultCommandProxy = EditorCommandProxy()

    static let highlightService = MarkdownHighlightService()
    nonisolated static let highlightDebounceNanoseconds: UInt64 = 20_000_000

    private let fileKind: FileKind
    private let fontName: String
    private let fontSize: CGFloat
    private let editorTheme: MarkdownEditorTheme
    private let syntaxTheme: MarkdownSyntaxTheme?
    private let customTheme: CustomThemeDocument?
    private let appearanceID: String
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
    private let developmentPresentation: MarkdownEditorDevelopmentPresentation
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
        self.fileKind = fileKind
        self.fontName = fontName
        self.fontSize = fontSize
        self.editorTheme = editorTheme
        self.syntaxTheme = syntaxTheme
        self.customTheme = customTheme
        self.appearanceID = appearanceID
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
        self.developmentPresentation = developmentPresentation
        self.developmentImageThumbnails = developmentImageThumbnails
        self.onWYSIWYGMechanismFailure = onWYSIWYGMechanismFailure
    }

    public var body: some View {
        let activeCommandProxy = commandProxy ?? defaultCommandProxy
        let highlightConfiguration = EditorHighlightConfiguration(
            fileKind: fileKind,
            editorTheme: editorTheme,
            customTheme: customTheme,
            fontName: fontName,
            fontSize: fontSize,
            appearanceID: appearanceID,
            developmentPresentation: developmentPresentation
        )

        MarkdownTextView(
            text: $text,
            styledText: nil,
            selection: .constant(nil),
            showsLineNumbers: showsLineNumbers,
            editorTheme: editorTheme,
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
            isWYSIWYGZeroWidthFoldingEnabled: developmentPresentation.enablesInlineFoldReveal,
            imageThumbnailPresentationConfiguration: developmentImageThumbnails,
            onWYSIWYGMechanismFailure: onWYSIWYGMechanismFailure,
            highlightConfiguration: highlightConfiguration,
            publishesSelectionBinding: false,
            font: MarkdownSyntaxHighlighter.editorFont(named: fontName, size: fontSize)
        )
        .onChange(of: fileKind) { _, newValue in
            activeCommandProxy.update(fileKind: newValue)
        }
        .onAppear {
            activeCommandProxy.update(fileKind: fileKind)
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
        if let visibleRange, visibleRange.location != NSNotFound, visibleRange.length > 0 {
            return EditorHighlightViewport.padded(visibleRange)
        }
        let fallbackLength = MarkdownSyntaxParser.visibleHighlightMinimumLength
        let selectionLocation = selection?.location ?? 0
        let anchor = selectionLocation == NSNotFound ? 0 : selectionLocation
        let safeAnchor = min(max(anchor, 0), Int.max - fallbackLength)
        return NSRange(location: safeAnchor, length: fallbackLength)
    }
}
