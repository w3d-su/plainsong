import AppKit
import Combine
import Foundation
import MarkdownCore
import os
import SwiftUI
import SyntaxKit

/// Equatable snapshot of syntax/presentation settings passed into the coordinator so
/// local typing never bounces through SwiftUI `@State`.
struct EditorHighlightConfiguration: Equatable {
    let fileKind: FileKind, editorTheme: MarkdownEditorTheme, customTheme: CustomThemeDocument?
    let fontName: String, fontSize: CGFloat, appearanceID: String
    let developmentPresentation: MarkdownEditorDevelopmentPresentation
}

/// Revision-fenced debounced highlight scheduler delegating to `MarkdownCore.HighlightScheduler`.
@MainActor
final class EditorHighlightScheduler: ObservableObject {
    typealias Debounce = HighlightScheduler.Debounce
    private let scheduler: HighlightScheduler
    private var pendingLocalEdit: (binding: EditorDocumentBindingID, source: String)?
    init(debounce: @escaping Debounce = { await MarkdownEditorView.waitForHighlightDebounce() }) {
        scheduler = HighlightScheduler(debounce: debounce)
    }

    func restart(
        revision: Int, localEdit: String? = nil, bindingID: EditorDocumentBindingID? = nil,
        apply: @escaping @MainActor (Int) async -> Void
    ) {
        guard scheduler.isActive else { return }
        pendingLocalEdit = localEdit.flatMap { edit in bindingID.map { ($0, edit) } }
        scheduler.restart { [weak self] _ in
            self?.pendingLocalEdit = nil
            await apply(revision)
        }
    }

    /// Consumes at most one SwiftUI observation of the edit still waiting to be highlighted.
    /// Sharing the same live buffer proves an exact match in constant time; a copy restarts.
    func consumeLocalEdit(_ source: String, bindingID: EditorDocumentBindingID?) -> Bool {
        defer { pendingLocalEdit = nil }
        guard let pendingLocalEdit, pendingLocalEdit.binding == bindingID else { return false }
        return source.utf8.withContiguousStorageIfAvailable { observed in
            pendingLocalEdit.source.utf8.withContiguousStorageIfAvailable { scheduled in
                observed.count == scheduled.count && observed.baseAddress == scheduled.baseAddress
            } ?? false
        } ?? false
    }

    func activate() {
        pendingLocalEdit = nil
        scheduler.activate()
    }

    func cancel() {
        pendingLocalEdit = nil
        scheduler.cancel()
    }
}

/// Padded highlight viewport window delegating core math to `MarkdownCore.HighlightViewportWindow`.
@MainActor
final class EditorHighlightViewport: ObservableObject {
    private var window = HighlightViewportWindow()
    var visibleRange: NSRange? {
        window.visibleRange
    }

    var requestedRange: NSRange? {
        window.requestedRange
    }

    func update(_ range: NSRange) -> Bool {
        window.update(range)
    }

    func didComplete(range: NSRange) {
        window.didComplete(range: range)
    }

    func beginRequest(selection: NSRange?) {
        window.didBeginRequest(range: MarkdownEditorView.highlightRequestRange(
            visibleRange: visibleRange, selection: selection
        ))
    }

    nonisolated static func padded(_ range: NSRange) -> NSRange {
        HighlightViewportWindow.padded(range)
    }
}

/// Pre-resolved font variants for one `(fontName, pointSize)` so highlighting avoids CoreText lookups per token.
final class EditorFontPalette: @unchecked Sendable {
    let regular, bold, italic, boldItalic: NSFont
    private let headings, italicHeadings: [NSFont]
    private struct CacheKey: Hashable { let fontName: String, sizeMilliPoints: Int }
    private static let cache = OSAllocatedUnfairLock(initialState: [CacheKey: EditorFontPalette]())

    static func palette(for baseFont: NSFont) -> EditorFontPalette {
        let key = CacheKey(fontName: baseFont.fontName, sizeMilliPoints: Int((baseFont.pointSize * 1000).rounded()))
        if let cached = cache.withLock({ $0[key] }) { return cached }
        let created = EditorFontPalette(baseFont: baseFont)
        cache.withLock { map in
            if map.count > 32 { map.removeAll() }
            map[key] = created
        }
        return created
    }

    init(baseFont: NSFont) {
        regular = baseFont
        bold = Self.deriveBold(baseFont, size: baseFont.pointSize, italic: false)
        italic = Self.addingTraits(.italic, to: baseFont)
        boldItalic = Self.deriveBold(baseFont, size: baseFont.pointSize, italic: true)
        let pt = baseFont.pointSize
        headings = (1 ... 6).map { Self.deriveBold(baseFont, size: pt + CGFloat(7 - $0), italic: false) }
        italicHeadings = (1 ... 6).map { Self.deriveBold(baseFont, size: pt + CGFloat(7 - $0), italic: true) }
    }

    func font(bold isBold: Bool, italic isItalic: Bool, headingLevel: Int) -> NSFont {
        if (1 ... 6).contains(headingLevel) { return (isItalic ? italicHeadings : headings)[headingLevel - 1] }
        return isBold ? (isItalic ? boldItalic : bold) : (isItalic ? italic : regular)
    }

    static func boldFont(for font: NSFont) -> NSFont {
        deriveBold(font, size: font.pointSize, italic: font.fontDescriptor.symbolicTraits.contains(.italic))
    }

    private static func deriveBold(_ font: NSFont, size: CGFloat, italic: Bool) -> NSFont {
        if !font.fontName.hasPrefix("."), let family = font.familyName {
            let traits: NSFontDescriptor.SymbolicTraits = italic ? [.bold, .italic] : [.bold]
            let desc = NSFontDescriptor(fontAttributes: [.family: family]).withSymbolicTraits(traits)
            if let cand = NSFont(descriptor: desc, size: size), cand.familyName == family,
               cand.fontDescriptor.symbolicTraits.contains(.bold) { return cand }
        }
        let sysBold = NSFont.monospacedSystemFont(ofSize: size, weight: .bold)
        return italic ? addingTraits(.italic, to: sysBold) : sysBold
    }

    private static func addingTraits(_ traits: NSFontDescriptor.SymbolicTraits, to font: NSFont) -> NSFont {
        let merged = font.fontDescriptor.symbolicTraits.union(traits)
        return NSFont(descriptor: font.fontDescriptor.withSymbolicTraits(merged), size: font.pointSize) ?? font
    }
}

actor MarkdownHighlightService {
    private struct CachedTheme {
        let document: CustomThemeDocument, fallback: MarkdownEditorTheme, theme: MarkdownSyntaxTheme
    }

    private let parser = try? MarkdownSyntaxParser()
    private var cachedCustomTheme: CachedTheme?

    // swiftlint:disable:next function_parameter_count
    func highlight(
        _ text: String, fileKind: FileKind, visibleRange: NSRange, theme: MarkdownEditorTheme,
        customTheme: CustomThemeDocument? = nil, fontName: String, fontSize: CGFloat,
        developmentPresentation: MarkdownEditorDevelopmentPresentation = .source, selection: NSRange? = nil
    ) -> MarkdownHighlightResult {
        let resolved: MarkdownSyntaxTheme = customTheme.map { doc in
            if let cached = cachedCustomTheme, cached.document == doc, cached.fallback == theme { return cached.theme }
            let next = MarkdownSyntaxTheme.resolving(doc, builtIn: theme)
            cachedCustomTheme = CachedTheme(document: doc, fallback: theme, theme: next)
            return next
        } ?? .builtIn(theme)
        return MarkdownSyntaxHighlighter(
            theme: resolved, baseFont: MarkdownSyntaxHighlighter.editorFont(named: fontName, size: fontSize)
        ).highlight(
            text, fileKind: fileKind, visibleRange: visibleRange, parser: parser,
            developmentPresentation: developmentPresentation, selection: selection
        )
    }
}

/// Plainsong's source editor abstraction (keeps STTextView inside EditorKit; project-reference.md §12).
@MainActor
public struct MarkdownEditorView: View {
    #if DEBUG
        @StateObject private var debugNavigationProbe = EditorNavigationDebugProbe.shared
    #endif
    @StateObject private var defaultCommandProxy = EditorCommandProxy()

    static let highlightService = MarkdownHighlightService()
    nonisolated static let highlightDebounceNanoseconds: UInt64 = 20_000_000

    private let fileKind: FileKind, documentIdentity: EditorDocumentIdentity?
    private let commandProxy: EditorCommandProxy?, editor: MarkdownTextView

    public init(
        text: Binding<String>, fileKind: FileKind,
        fontName: String = MarkdownSyntaxHighlighter.systemMonospacedFontName,
        fontSize: CGFloat = MarkdownSyntaxHighlighter.defaultFont.pointSize,
        editorTheme: MarkdownEditorTheme = .standard, syntaxTheme: MarkdownSyntaxTheme? = nil,
        customTheme: CustomThemeDocument? = nil, appearanceID: String = "standard",
        showsLineNumbers: Bool = true, focusRequestID: Int = 0,
        documentIdentity: EditorDocumentIdentity? = nil, documentBindingID: EditorDocumentBindingID? = nil,
        onDocumentBindingLifecycle: ((EditorDocumentBindingLifecycleEvent) -> Void)? = nil,
        documentSourceContract: EditorDocumentSourceContract? = nil,
        navigationCommand: EditorNavigationCommand? = nil, findMatchHighlight: EditorFindMatchHighlightRequest? = nil,
        scrollProxy: EditorScrollProxy? = nil, commandProxy: EditorCommandProxy? = nil,
        completionWorkspace: CompletionWorkspace = .empty,
        imageAssetInserter: EditorImageAssetInserter? = nil, imageAssetContextID: String? = nil,
        _developmentPresentation developmentPresentation: MarkdownEditorDevelopmentPresentation = .source,
        _developmentImageThumbnails developmentImageThumbnails: EditorImageThumbnailConfiguration? = nil,
        onWYSIWYGMechanismFailure: ((String) -> Void)? = nil
    ) {
        self.fileKind = fileKind
        self.documentIdentity = documentIdentity
        self.commandProxy = commandProxy
        let config = EditorHighlightConfiguration(
            fileKind: fileKind, editorTheme: editorTheme, customTheme: customTheme,
            fontName: fontName, fontSize: fontSize, appearanceID: appearanceID,
            developmentPresentation: developmentPresentation
        )
        editor = MarkdownTextView(
            text: text, styledText: nil, selection: .constant(nil), showsLineNumbers: showsLineNumbers,
            editorTheme: editorTheme, syntaxTheme: syntaxTheme, focusRequestID: focusRequestID,
            documentIdentity: documentIdentity, documentBindingID: documentBindingID,
            onDocumentBindingLifecycle: onDocumentBindingLifecycle, documentSourceContract: documentSourceContract,
            navigationCommand: navigationCommand, findMatchHighlight: findMatchHighlight,
            scrollProxy: scrollProxy, commandProxy: commandProxy, completionWorkspace: completionWorkspace,
            imageAssetInserter: imageAssetInserter, imageAssetContextID: imageAssetContextID,
            isWYSIWYGZeroWidthFoldingEnabled: developmentPresentation.enablesInlineFoldReveal,
            imageThumbnailPresentationConfiguration: developmentImageThumbnails,
            onWYSIWYGMechanismFailure: onWYSIWYGMechanismFailure, highlightConfiguration: config,
            publishesSelectionBinding: false, font: MarkdownSyntaxHighlighter.editorFont(
                named: fontName,
                size: fontSize
            )
        )
    }

    public var body: some View {
        let activeProxy = commandProxy ?? defaultCommandProxy
        editor.withCommandProxy(activeProxy)
            .onChange(of: fileKind) { _, next in activeProxy.update(fileKind: next) }
            .onAppear { activeProxy.update(fileKind: fileKind) }
        #if DEBUG
            .overlay(alignment: .topLeading) {
                let obs = debugNavigationProbe.observation
                let label = obs?.documentIdentity == documentIdentity
                    ? obs.map { "\($0.selection.location):\($0.selection.length)" } ?? "none" : "none"
                Text("Editor navigation selection")
                    .font(.system(size: 1)).frame(width: 1, height: 1).opacity(0.001)
                    .accessibilityElement(children: .ignore)
                    .accessibilityIdentifier("plainsong.debug.editor.selectedRange")
                    .accessibilityLabel("Editor UTF-16 selection \(label)")
            }
        #endif
    }

    nonisolated static func waitForHighlightDebounce(nanoseconds: UInt64 = highlightDebounceNanoseconds) async -> Bool {
        await (try? Task.sleep(nanoseconds: nanoseconds)) != nil && !Task.isCancelled
    }

    nonisolated static func shouldApplyScheduledHighlight(
        revision: Int, currentRevision: Int, taskIsCancelled: Bool
    ) -> Bool {
        !taskIsCancelled && revision == currentRevision
    }

    nonisolated static func highlightRequestRange(visibleRange: NSRange?, selection: NSRange?) -> NSRange {
        if let vis = visibleRange, vis.location != NSNotFound, vis.length > 0 {
            return EditorHighlightViewport.padded(vis)
        }
        let fallback = MarkdownSyntaxParser.visibleHighlightMinimumLength
        let loc = selection?.location ?? 0, anchor = min(max(loc == NSNotFound ? 0 : loc, 0), Int.max - fallback)
        return NSRange(anchor, fallback)
    }
}
