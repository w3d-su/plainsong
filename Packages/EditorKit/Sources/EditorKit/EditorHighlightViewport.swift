import AppKit
import Combine
import Foundation
import MarkdownCore
import os
import SyntaxKit

/// Revision-fenced debounced highlight scheduler delegating to `MarkdownCore.HighlightScheduler`.
@MainActor
final class EditorHighlightScheduler: ObservableObject {
    typealias Debounce = HighlightScheduler.Debounce
    private let scheduler: HighlightScheduler

    init(debounce: @escaping Debounce = { await MarkdownEditorView.waitForHighlightDebounce() }) {
        scheduler = HighlightScheduler(debounce: debounce)
    }

    func restart(revision: Int, apply: @escaping @MainActor (Int) async -> Void) {
        scheduler.restart { _ in await apply(revision) }
    }

    func activate() {
        scheduler.activate()
    }

    func cancel() {
        scheduler.cancel()
    }
}

/// Padded highlight viewport window. Kept unpublished so scrolling inside the prepared
/// window never rebuilds SwiftUI or restarts the parser.
@MainActor
final class EditorHighlightViewport: ObservableObject {
    private(set) var visibleRange: NSRange?
    private(set) var requestedRange: NSRange?

    func update(_ range: NSRange) -> Bool {
        guard Self.isValid(range), range.length > 0, range != visibleRange else { return false }
        visibleRange = range
        guard let requestedRange else { return true }
        return range.location < requestedRange.location || NSMaxRange(range) > NSMaxRange(requestedRange)
    }

    func beginRequest(selection: NSRange?) {
        requestedRange = MarkdownEditorView.highlightRequestRange(visibleRange: visibleRange, selection: selection)
    }

    func didComplete(range: NSRange) {
        requestedRange = range
    }

    nonisolated static func padded(_ range: NSRange) -> NSRange {
        guard isValid(range) else { return NSRange(location: 0, length: 0) }
        let padding = max(1024, min(4096, range.length / 2))
        let start = max(0, range.location - padding)
        let end = NSMaxRange(range)
        return NSRange(location: start, length: end + min(padding, Int.max - end) - start)
    }

    private nonisolated static func isValid(_ range: NSRange) -> Bool {
        range.location != NSNotFound && range.location >= 0 && range.length >= 0
            && range.location <= Int.max - range.length
    }
}

/// Pre-resolved font variants for one `(fontName, pointSize)` so highlighting never runs
/// CoreText `NSFontDescriptor` lookups per token.
final class EditorFontPalette: @unchecked Sendable {
    let regular: NSFont
    let bold: NSFont
    let italic: NSFont
    let boldItalic: NSFont
    private let headings: [NSFont]
    private let italicHeadings: [NSFont]

    private struct CacheKey: Hashable {
        let fontName: String
        let sizeMilliPoints: Int
    }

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
        headings = (1 ... 6)
            .map { Self.deriveBold(baseFont, size: baseFont.pointSize + CGFloat(7 - $0), italic: false) }
        italicHeadings = (1 ... 6).map {
            Self.deriveBold(baseFont, size: baseFont.pointSize + CGFloat(7 - $0), italic: true)
        }
    }

    func font(bold isBold: Bool, italic isItalic: Bool, headingLevel: Int) -> NSFont {
        if headingLevel >= 1, headingLevel <= 6 {
            return isItalic ? italicHeadings[headingLevel - 1] : headings[headingLevel - 1]
        }
        switch (isBold, isItalic) {
        case (false, false): return regular
        case (true, false): return bold
        case (false, true): return italic
        case (true, true): return boldItalic
        }
    }

    static func boldFont(for font: NSFont) -> NSFont {
        let isItalic = font.fontDescriptor.symbolicTraits.contains(.italic)
        return deriveBold(font, size: font.pointSize, italic: isItalic)
    }

    private static func deriveBold(_ font: NSFont, size: CGFloat, italic: Bool) -> NSFont {
        if !font.fontName.hasPrefix("."), let family = font.familyName {
            var traits: NSFontDescriptor.SymbolicTraits = [.bold]
            if italic { traits.insert(.italic) }
            let descriptor = NSFontDescriptor(fontAttributes: [.family: family]).withSymbolicTraits(traits)
            if let candidate = NSFont(descriptor: descriptor, size: size),
               candidate.familyName == family,
               candidate.fontDescriptor.symbolicTraits.contains(.bold)
            {
                return candidate
            }
        }
        let systemBold = NSFont.monospacedSystemFont(ofSize: size, weight: .bold)
        return italic ? addingTraits(.italic, to: systemBold) : systemBold
    }

    private static func addingTraits(_ traits: NSFontDescriptor.SymbolicTraits, to font: NSFont) -> NSFont {
        let merged = font.fontDescriptor.symbolicTraits.union(traits)
        return NSFont(descriptor: font.fontDescriptor.withSymbolicTraits(merged), size: font.pointSize) ?? font
    }
}

actor MarkdownHighlightService {
    private struct CachedTheme {
        let document: CustomThemeDocument
        let fallback: MarkdownEditorTheme
        let theme: MarkdownSyntaxTheme
    }

    private let parser: MarkdownSyntaxParser?
    private var cachedCustomTheme: CachedTheme?

    init() {
        parser = try? MarkdownSyntaxParser()
    }

    // swiftlint:disable:next function_parameter_count
    func highlight(
        _ text: String,
        fileKind: FileKind,
        visibleRange: NSRange,
        theme: MarkdownEditorTheme,
        customTheme: CustomThemeDocument? = nil,
        fontName: String,
        fontSize: CGFloat,
        developmentPresentation: MarkdownEditorDevelopmentPresentation = .source,
        selection: NSRange? = nil
    ) -> MarkdownHighlightResult {
        let resolvedTheme = syntaxTheme(for: customTheme, fallback: theme)
        let highlighter = MarkdownSyntaxHighlighter(
            theme: resolvedTheme,
            baseFont: MarkdownSyntaxHighlighter.editorFont(named: fontName, size: fontSize)
        )
        return highlighter.highlight(
            text, fileKind: fileKind, visibleRange: visibleRange, parser: parser,
            developmentPresentation: developmentPresentation, selection: selection
        )
    }

    private func syntaxTheme(for document: CustomThemeDocument?, fallback: MarkdownEditorTheme) -> MarkdownSyntaxTheme {
        guard let document else { return .builtIn(fallback) }
        if let cached = cachedCustomTheme, cached.document == document, cached.fallback == fallback {
            return cached.theme
        }
        let resolved = MarkdownSyntaxTheme.resolving(document, builtIn: fallback)
        cachedCustomTheme = CachedTheme(document: document, fallback: fallback, theme: resolved)
        return resolved
    }
}
