import AppKit
import CoreText
import Foundation
import os

/// Presentation selector used by source mode and Experimental WYSIWYG.
public enum MarkdownEditorDevelopmentPresentation: Equatable, Sendable {
    case source
    case inlineFoldReveal
    case inlineFoldRevealWithLinkFolding

    var enablesInlineFoldReveal: Bool {
        self != .source
    }

    var enablesLinkFolding: Bool {
        self == .inlineFoldRevealWithLinkFolding
    }
}

struct WYSIWYGInlineFoldPresentation {
    static let foldedDelimiterAttribute = NSAttributedString.Key("app.plainsong.wysiwyg.foldedDelimiter")

    let theme: MarkdownSyntaxTheme
    let baseFont: NSFont

    func apply(plan: WYSIWYGFoldPlan, visibleRange: NSRange, to attributed: NSMutableAttributedString) {
        for region in plan.regions where Self.includes(region.kind, linkFoldingEnabled: plan.linkFoldingEnabled) {
            let intersection = NSIntersectionRange(region.contentRange, visibleRange)
            guard intersection.length > 0 else { continue }
            let local = intersection.offset(by: -visibleRange.location)
            guard NSMaxRange(local) <= attributed.length else { continue }
            switch region.kind {
            case .strikethrough:
                attributed.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: local)
            case .inlineCode:
                attributed.addAttributes(
                    [.font: baseFont, .foregroundColor: theme.codeColor, .backgroundColor: theme.codeBackgroundColor],
                    range: local
                )
            case .heading, .strong, .emphasis, .link:
                break
            }
        }
        Self.applyFoldedDelimiterAttributes(plan: plan, visibleRange: visibleRange, to: attributed)
    }

    static func applyFoldedDelimiterAttributes(
        plan: WYSIWYGFoldPlan, visibleRange: NSRange, to attributed: NSMutableAttributedString
    ) {
        for region in plan.regions
            where !region.isRevealed && includes(region.kind, linkFoldingEnabled: plan.linkFoldingEnabled)
        {
            for range in region.foldRanges {
                let intersection = NSIntersectionRange(range, visibleRange)
                guard intersection.length > 0 else { continue }
                let local = intersection.offset(by: -visibleRange.location)
                guard NSMaxRange(local) <= attributed.length else { continue }
                attributed.addAttribute(foldedDelimiterAttribute, value: true, range: local)
            }
        }
    }

    static func includes(_ kind: WYSIWYGFoldRegion.Kind, linkFoldingEnabled: Bool) -> Bool {
        kind != .link || linkFoldingEnabled
    }

    static func containsFoldedDelimiterAttributes(_ attributes: [NSAttributedString.Key: Any]) -> Bool {
        attributes[foldedDelimiterAttribute] as? Bool == true
    }
}

/// Replaces line-ending projected U+200B units with a near-zero-width kerned hanging space so
/// TextKit 2 segment frames never collapse to x = 0 at line ends.
enum WYSIWYGLineEndHangingSpace {
    static let fontSize: CGFloat = 0.01
    private static let zeroWidthSpace: unichar = 0x200B

    private struct CacheKey: Hashable {
        let fontName: String
        let sizeMilliPoints: Int
    }

    private struct CachedHangingFont: @unchecked Sendable {
        let font: NSFont
        let kern: CGFloat
    }

    private static let cache = OSAllocatedUnfairLock(initialState: [CacheKey: CachedHangingFont]())

    static func isLineTerminator(_ unit: unichar) -> Bool {
        unit == 0x000A || unit == 0x000D || unit == 0x0085 || unit == 0x2028 || unit == 0x2029
    }

    static func apply(to paragraph: NSMutableAttributedString, projectedRanges: [NSRange]) {
        guard !projectedRanges.isEmpty else { return }
        let string = paragraph.mutableString
        let length = string.length
        var hangingOffsets: Set<Int> = []
        for range in projectedRanges where range.length > 0 {
            let end = NSMaxRange(range)
            guard end <= length,
                  end == length || isLineTerminator(string.character(at: end)),
                  string.character(at: end - 1) == zeroWidthSpace
            else { continue }
            hangingOffsets.insert(end - 1)
        }
        for offset in hangingOffsets {
            let unit = NSRange(location: offset, length: 1)
            let base = paragraph.attribute(.font, at: offset, effectiveRange: nil) as? NSFont
                ?? MarkdownSyntaxHighlighter.defaultFont
            let entry = hangingFont(for: base)
            string.replaceCharacters(in: unit, with: " ")
            paragraph.addAttributes([.font: entry.font, .kern: entry.kern], range: unit)
        }
    }

    private static func hangingFont(for font: NSFont) -> CachedHangingFont {
        let key = CacheKey(fontName: font.fontName, sizeMilliPoints: Int((font.pointSize * 1000).rounded()))
        if let cached = cache.withLock({ $0[key] }) { return cached }
        let hanging = NSFont(descriptor: font.fontDescriptor, size: fontSize) ?? font
        var character: UniChar = 0x0020
        var glyph: CGGlyph = 0
        var advance = CGSize.zero
        if CTFontGetGlyphsForCharacters(hanging, &character, &glyph, 1) {
            CTFontGetAdvancesForGlyphs(hanging, .horizontal, &glyph, &advance, 1)
        }
        let created = CachedHangingFont(font: hanging, kern: -advance.width)
        cache.withLock { map in
            if map.count > 64 { map.removeAll() }
            map[key] = created
        }
        return created
    }
}

// TextKit 2 projection delegate for Experimental WYSIWYG.
// Scans attributes in-place on `textStorage` before copying plain paragraphs, and preserves
// all line terminators so multiline links/images never corrupt paragraph boundaries.
// swiftlint:disable:next type_name
final class WYSIWYGZeroWidthTextContentStorageDelegate: NSObject, NSTextContentStorageDelegate {
    private struct ParagraphMarkers {
        var foldedRanges: [NSRange] = []
        var imageMarkers: [(range: NSRange, marker: WYSIWYGImagePresentationMarker)] = []
        var tableMarkers: [(range: NSRange, marker: WYSIWYGTableRowPresentationMarker)] = []
        var isEmpty: Bool {
            foldedRanges.isEmpty && imageMarkers.isEmpty && tableMarkers.isEmpty
        }
    }

    weak var previousDelegate: NSTextContentStorageDelegate?
    var imagePresentationGeneration: UInt64?
    var tablePresentationGeneration: UInt64?

    init(previousDelegate: NSTextContentStorageDelegate? = nil) {
        self.previousDelegate = previousDelegate
        super.init()
    }

    func textContentStorage(
        _ textContentStorage: NSTextContentStorage,
        textParagraphWith range: NSRange
    ) -> NSTextParagraph? {
        guard let textStorage = textContentStorage.textStorage else { return nil }
        let markers = collectMarkers(in: textStorage, range: range)
        guard !markers.isEmpty else {
            return previousDelegate?.textContentStorage?(textContentStorage, textParagraphWith: range)
        }
        guard let paragraph = textStorage.attributedSubstring(from: range).mutableCopy() as? NSMutableAttributedString
        else { return nil }

        let projectedFolds = replaceFoldedPreservingLineTerminators(markers.foldedRanges, in: paragraph)
        let projectedImages = projectImages(markers.imageMarkers, in: paragraph)
        var projectedTableTrailing: [NSRange] = []
        for entry in markers.tableMarkers {
            projectedTableTrailing.append(contentsOf: entry.marker.project(
                into: paragraph, rowLocation: entry.range.location
            ))
        }
        WYSIWYGLineEndHangingSpace.apply(
            to: paragraph,
            projectedRanges: projectedFolds + projectedImages + projectedTableTrailing
        )
        precondition(paragraph.length == range.length, "WYSIWYG projection must preserve every raw UTF-16 offset")
        return NSTextParagraph(attributedString: paragraph)
    }

    private func collectMarkers(in textStorage: NSTextStorage, range: NSRange) -> ParagraphMarkers {
        var markers = ParagraphMarkers()
        textStorage.enumerateAttribute(
            WYSIWYGInlineFoldPresentation.foldedDelimiterAttribute, in: range
        ) { value, attrRange, _ in
            if (value as? Bool) == true { markers.foldedRanges.append(attrRange.offset(by: -range.location)) }
        }
        if let imageGen = imagePresentationGeneration {
            textStorage.enumerateAttribute(
                WYSIWYGImagePresentationMarker.attribute, in: range
            ) { value, attrRange, _ in
                if let marker = value as? WYSIWYGImagePresentationMarker,
                   marker.generation == imageGen,
                   attrRange == marker.sourceRange
                {
                    markers.imageMarkers.append((attrRange.offset(by: -range.location), marker))
                }
            }
        }
        if let tableGen = tablePresentationGeneration {
            textStorage.enumerateAttribute(
                WYSIWYGTableRowPresentationMarker.attribute, in: range
            ) { value, attrRange, _ in
                if let marker = value as? WYSIWYGTableRowPresentationMarker,
                   marker.generation == tableGen,
                   attrRange == marker.rowRange
                {
                    markers.tableMarkers.append((attrRange.offset(by: -range.location), marker))
                }
            }
        }
        return markers
    }

    private func projectImages(
        _ imageMarkers: [(range: NSRange, marker: WYSIWYGImagePresentationMarker)],
        in paragraph: NSMutableAttributedString
    ) -> [NSRange] {
        var projected: [NSRange] = []
        for entry in imageMarkers where entry.range.length > 0 && !containsLineTerminator(
            in: paragraph.mutableString, range: entry.range
        ) {
            paragraph.mutableString.replaceCharacters(
                in: entry.range,
                with: "\u{FFFC}" + String(repeating: "\u{200B}", count: entry.range.length - 1)
            )
            let head = NSRange(location: entry.range.location, length: 1)
            paragraph.addAttribute(.attachment, value: entry.marker.makeAttachment(), range: head)
            paragraph.addAttribute(.font, value: entry.marker.lineHeightFont, range: head)
            projected.append(entry.range)
        }
        if !projected.isEmpty { WYSIWYGImagePresentationMetrics.paintLinesWhereLaidOut(in: paragraph) }
        return projected
    }

    private func replaceFoldedPreservingLineTerminators(
        _ foldedRanges: [NSRange], in paragraph: NSMutableAttributedString
    ) -> [NSRange] {
        let string = paragraph.mutableString
        var projected: [NSRange] = []
        for fold in foldedRanges where fold.length > 0 {
            var runStart = fold.location
            let end = NSMaxRange(fold)
            var cursor = fold.location
            while cursor < end {
                if WYSIWYGLineEndHangingSpace.isLineTerminator(string.character(at: cursor)) {
                    if cursor > runStart {
                        let sub = NSRange(location: runStart, length: cursor - runStart)
                        string.replaceCharacters(in: sub, with: String(repeating: "\u{200B}", count: sub.length))
                        projected.append(sub)
                    }
                    runStart = cursor + 1
                }
                cursor += 1
            }
            if end > runStart {
                let sub = NSRange(location: runStart, length: end - runStart)
                string.replaceCharacters(in: sub, with: String(repeating: "\u{200B}", count: sub.length))
                projected.append(sub)
            }
        }
        return projected
    }

    private func containsLineTerminator(in string: NSMutableString, range: NSRange) -> Bool {
        for offset in range.location ..< NSMaxRange(range)
            where WYSIWYGLineEndHangingSpace.isLineTerminator(string.character(at: offset))
        {
            return true
        }
        return false
    }
}
