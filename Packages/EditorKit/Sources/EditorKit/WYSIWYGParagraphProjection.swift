import AppKit
import CoreText
import Foundation
import os
import STTextView

/// Presentation selector used by source mode and Experimental WYSIWYG.
public enum MarkdownEditorDevelopmentPresentation: Equatable, Sendable {
    case source, inlineFoldReveal, inlineFoldRevealWithLinkFolding
    var enablesInlineFoldReveal: Bool {
        self != .source
    }

    var enablesLinkFolding: Bool {
        self == .inlineFoldRevealWithLinkFolding
    }
}

struct WYSIWYGInlineFoldPresentation {
    static let foldedDelimiterAttribute = NSAttributedString.Key("app.plainsong.wysiwyg.foldedDelimiter")
    let theme: MarkdownSyntaxTheme, baseFont: NSFont

    func apply(plan: WYSIWYGFoldPlan, visibleRange: NSRange, to attributed: NSMutableAttributedString) {
        for reg in plan.regions where Self.includes(reg.kind, linkFoldingEnabled: plan.linkFoldingEnabled) {
            let clip = NSIntersectionRange(reg.contentRange, visibleRange)
            let local = clip.offset(by: -visibleRange.location)
            guard clip.length > 0, NSMaxRange(local) <= attributed.length else { continue }
            if reg.kind == .strikethrough {
                attributed.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: local)
            } else if reg.kind == .inlineCode {
                attributed.addAttributes(
                    [.font: baseFont, .foregroundColor: theme.codeColor, .backgroundColor: theme.codeBackgroundColor],
                    range: local
                )
            }
        }
        Self.applyFoldedDelimiterAttributes(plan: plan, visibleRange: visibleRange, to: attributed)
    }

    static func applyFoldedDelimiterAttributes(
        plan: WYSIWYGFoldPlan, visibleRange: NSRange, to attributed: NSMutableAttributedString
    ) {
        for reg in plan.regions where !reg.isRevealed && includes(
            reg.kind,
            linkFoldingEnabled: plan.linkFoldingEnabled
        ) {
            for range in reg.foldRanges {
                let clip = NSIntersectionRange(range, visibleRange), local = clip.offset(by: -visibleRange.location)
                if clip.length > 0, NSMaxRange(local) <= attributed.length {
                    attributed.addAttribute(foldedDelimiterAttribute, value: true, range: local)
                }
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
    /// Point size of the hanging space: its advance is about 0.0006 em, under 0.01 pt.
    static let fontSize: CGFloat = 0.01
    private static let zeroWidthSpace: unichar = 0x200B
    private struct CacheKey: Hashable { let fontName: String, sizeMilliPoints: Int }
    private struct CachedHangingFont: @unchecked Sendable { let font: NSFont, kern: CGFloat }
    private static let cache = OSAllocatedUnfairLock(initialState: [CacheKey: CachedHangingFont]())

    /// The terminators `NSString.paragraphRange(for:)` and TextKit line layout break on.
    static func isLineTerminator(_ unit: unichar) -> Bool {
        unit == 0x000A || unit == 0x000D || unit == 0x0085 || unit == 0x2028 || unit == 0x2029
    }

    static func containsLineTerminator(_ range: NSRange, in text: NSString) -> Bool {
        (range.location ..< NSMaxRange(range)).contains { isLineTerminator(text.character(at: $0)) }
    }

    /// Replaces the last unit of each projected run that ends a line in `paragraph` with a
    /// hanging space. Only projected U+200B units change; one UTF-16 unit becomes one, so
    /// the paragraph keeps every raw offset. `projectedRanges` are paragraph-relative.
    static func apply(to paragraph: NSMutableAttributedString, projectedRanges: [NSRange]) {
        guard !projectedRanges.isEmpty else { return }
        let str = paragraph.mutableString, len = str.length
        var hanging: Set<Int> = []
        for range in projectedRanges where range.length > 0 {
            let end = NSMaxRange(range)
            if end <= len, end == len || isLineTerminator(str.character(at: end)),
               str.character(at: end - 1) == zeroWidthSpace { hanging.insert(end - 1) }
        }
        for off in hanging {
            let unit = NSRange(off, 1)
            let base = (paragraph.attribute(.font, at: off, effectiveRange: nil) as? NSFont)
                ?? MarkdownSyntaxHighlighter.defaultFont
            let key = CacheKey(fontName: base.fontName, sizeMilliPoints: Int((base.pointSize * 1000).rounded()))
            let entry = cache.withLock { $0[key] } ?? {
                let font = NSFont(descriptor: base.fontDescriptor, size: fontSize) ?? base
                var ch: UniChar = 0x0020, glyph: CGGlyph = 0, adv = CGSize.zero
                if CTFontGetGlyphsForCharacters(font, &ch, &glyph, 1) {
                    CTFontGetAdvancesForGlyphs(font, .horizontal, &glyph, &adv, 1)
                }
                let created = CachedHangingFont(font: font, kern: -adv.width)
                cache.withLock { map in
                    if map.count > 64 { map.removeAll() }
                    map[key] = created
                }
                return created
            }()
            str.replaceCharacters(in: unit, with: " ")
            paragraph.addAttributes([.font: entry.font, .kern: entry.kern], range: unit)
        }
    }
}

// TextKit 2 projection delegate for Experimental WYSIWYG.
// swiftlint:disable:next type_name
final class WYSIWYGZeroWidthTextContentStorageDelegate: NSObject, NSTextContentStorageDelegate {
    weak var previousDelegate: NSTextContentStorageDelegate?
    var imagePresentationGeneration, tablePresentationGeneration: UInt64?
    init(previousDelegate: NSTextContentStorageDelegate? = nil) {
        self.previousDelegate = previousDelegate
        super.init()
    }

    func textContentStorage(_ storage: NSTextContentStorage, textParagraphWith range: NSRange) -> NSTextParagraph? {
        guard let textStorage = storage.textStorage else { return nil }
        var folded: [NSRange] = []
        var images: [(range: NSRange, marker: WYSIWYGImagePresentationMarker)] = []
        var tables: [(range: NSRange, marker: WYSIWYGTableRowPresentationMarker)] = []
        let foldAttr = WYSIWYGInlineFoldPresentation.foldedDelimiterAttribute
        textStorage.enumerateAttribute(foldAttr, in: range) { val, sub, _ in
            if (val as? Bool) == true { folded.append(sub.offset(by: -range.location)) }
        }
        if let gen = imagePresentationGeneration {
            textStorage.enumerateAttribute(WYSIWYGImagePresentationMarker.attribute, in: range) { val, sub, _ in
                if let mk = val as? WYSIWYGImagePresentationMarker, mk.generation == gen, sub == mk.sourceRange {
                    images.append((sub.offset(by: -range.location), mk))
                }
            }
        }
        if let gen = tablePresentationGeneration {
            textStorage.enumerateAttribute(WYSIWYGTableRowPresentationMarker.attribute, in: range) { val, sub, _ in
                if let mk = val as? WYSIWYGTableRowPresentationMarker, mk.generation == gen, sub == mk.rowRange {
                    tables.append((sub.offset(by: -range.location), mk))
                }
            }
        }
        guard !folded.isEmpty || !images.isEmpty || !tables.isEmpty else {
            return previousDelegate?.textContentStorage?(storage, textParagraphWith: range)
        }
        guard let para = textStorage.attributedSubstring(from: range).mutableCopy() as? NSMutableAttributedString
        else { return nil }
        let foldRuns = replaceFoldedPreservingLineTerminators(folded, in: para)
        let imgRuns = projectImages(images, in: para)
        let tblRuns = tables.flatMap { $0.marker.project(into: para, rowLocation: $0.range.location) }
        WYSIWYGLineEndHangingSpace.apply(to: para, projectedRanges: foldRuns + imgRuns + tblRuns)
        precondition(para.length == range.length, "WYSIWYG projection must preserve every raw UTF-16 offset")
        return NSTextParagraph(attributedString: para)
    }

    private func projectImages(
        _ imageMarkers: [(range: NSRange, marker: WYSIWYGImagePresentationMarker)], in para: NSMutableAttributedString
    ) -> [NSRange] {
        var projected: [NSRange] = []
        let str = para.mutableString
        for entry in imageMarkers
            where entry.range.length > 0 && !WYSIWYGLineEndHangingSpace.containsLineTerminator(entry.range, in: str)
        {
            let rep = "\u{FFFC}" + String(repeating: "\u{200B}", count: entry.range.length - 1)
            str.replaceCharacters(in: entry.range, with: rep)
            let mk = entry.marker, att = NSTextAttachment(), sz = mk.canvasSize
            att.image = mk.image
            att.allowsTextAttachmentView = false
            att.bounds = NSRect(x: 0, y: mk.lineHeightFont.descender, width: sz.width, height: sz.height)
            para.addAttributes([.attachment: att, .font: mk.lineHeightFont], range: NSRange(entry.range.location, 1))
            projected.append(entry.range)
        }
        if !projected.isEmpty { WYSIWYGImagePresentationMetrics.paintLinesWhereLaidOut(in: para) }
        return projected
    }

    private func replaceFoldedPreservingLineTerminators(
        _ foldedRanges: [NSRange], in para: NSMutableAttributedString
    ) -> [NSRange] {
        let str = para.mutableString
        var projected: [NSRange] = []
        let emit = { (start: Int, end: Int) in
            guard end > start else { return }
            let sub = NSRange(start, end - start)
            str.replaceCharacters(in: sub, with: String(repeating: "\u{200B}", count: sub.length))
            projected.append(sub)
        }
        for fold in foldedRanges where fold.length > 0 {
            var runStart = fold.location
            let end = NSMaxRange(fold)
            for pos in fold.location ..< end where WYSIWYGLineEndHangingSpace.isLineTerminator(str.character(at: pos)) {
                emit(runStart, pos)
                runStart = pos + 1
            }
            emit(runStart, end)
        }
        return projected
    }
}

/// Maps a pointer location to a raw UTF-16 caret offset in Experimental WYSIWYG.
enum WYSIWYGPointerHitTest {
    struct Result: Equatable { let offset: Int?, laidOutBand: Bool, visitedFragments: Int }
    private struct NearestHit { let dist: CGFloat, line: NSTextLineFragment, frame: CGRect, frag: NSTextLayoutFragment }
    /// Default line heights the band reaches above and below the point. Lines touch
    /// vertically, so a point inside the text has lines on both sides within one line.
    static let bandReachInLines: CGFloat = 3

    /// `point` is in text container coordinates (STTextView's content view). The nearest
    /// line by vertical distance wins, the first one on a tie, as when every line was scanned.
    @MainActor
    static func characterIndex(at point: CGPoint, in textView: STTextView) -> Result {
        let lm = textView.textLayoutManager, doc = textView.textContentManager.documentRange
        let vp: (offset: Int?, visited: Int) = if let vr = lm.textViewportLayoutController.viewportRange,
                                                  vr.location.compare(doc.endLocation) != .orderedDescending
        { scan(from: vr.location, before: vr.endLocation, maxY: .infinity, at: point, in: textView) } else { (nil, 0) }
        if let offset = vp.offset { return .init(offset: offset, laidOutBand: false, visitedFragments: vp.visited) }
        let band = bandScan(at: point, in: textView)
        return .init(offset: band.offset, laidOutBand: true, visitedFragments: vp.visited + band.visited)
    }

    /// TextKit's lookups by position scan the fragment frames above the point (~10 ms each at
    /// 60,000 lines), but lay out and create only the paragraphs of the rect they are given.
    @MainActor
    private static func bandScan(at point: CGPoint, in textView: STTextView) -> (offset: Int?, visited: Int) {
        let lm = textView.textLayoutManager, font = textView.font
        let reach = bandReachInLines * (font.ascender - font.descender + font.leading)
            * max(textView.defaultParagraphStyle.lineHeightMultiple, 1)
        let minY = max(0, point.y - reach), wid = textView.textContainer.size.width
        let band = CGRect(x: 0, y: minY, width: wid, height: max(point.y + reach - minY, 1))
        let next = textView.viewportBounds(for: lm.textViewportLayoutController)
        let loY = (next.minY ... next.maxY).contains(point.y) ? min(next.minY, band.minY) : band.minY
        lm.ensureLayout(for: CGRect(x: 0, y: loY, width: band.width, height: band.maxY - loY))
        var tail: NSTextLayoutFragment?
        if lm.textLayoutFragment(for: band.origin) == nil {
            lm.enumerateTextLayoutFragments(from: nil, options: [.reverse]) {
                tail = $0
                return false
            }
            if let cur = tail, cur.state != .layoutAvailable || cur.layoutFragmentFrame.maxY > band.minY { tail = nil }
        }
        guard let start = lm.textLayoutFragment(for: band.origin) ?? tail else { return (nil, 0) }
        return scan(from: start.rangeInElement.location, before: nil, maxY: band.maxY, at: point, in: textView)
    }

    /// Visits laid-out fragments from `location` until no later line can be nearer the point.
    /// A fragment at `end` or below `maxY` stops the walk before it is visited, and so does a
    /// fragment without layout: enumerating without `.ensuresLayout` lays nothing out, where
    /// TextKit would have laid out the first fragment past the bound before the check ran.
    /// The offset is nil unless the visited lines enclose the point or end the document on
    /// the side the point lies.
    @MainActor
    private static func scan(
        from location: NSTextLocation, before end: NSTextLocation?, maxY: CGFloat, at point: CGPoint,
        in textView: STTextView
    ) -> (offset: Int?, visited: Int) {
        let cm = textView.textContentManager
        var nearest: NearestHit?, visited = 0, firstMinY: CGFloat?, lastMaxY = -CGFloat.infinity, stopped = false
        textView.textLayoutManager.enumerateTextLayoutFragments(from: location) { frag in
            let pastEnd = end.map { frag.rangeInElement.location.compare($0) != .orderedAscending } ?? false
            guard !pastEnd, frag.layoutFragmentFrame.minY <= maxY, frag.state == .layoutAvailable else {
                stopped = true
                return false
            }
            visited += 1
            let origin = frag.layoutFragmentFrame.origin
            for lineFrag in frag.textLineFragments {
                let frame = lineFrag.typographicBounds.offsetBy(dx: origin.x, dy: origin.y)
                firstMinY = firstMinY ?? frame.minY
                lastMaxY = max(lastMaxY, frame.maxY)
                let dist = point.y < frame.minY ? frame.minY - point.y : max(0, point.y - frame.maxY)
                if let cur = nearest, dist >= cur.dist {
                    if frame.minY > point.y {
                        stopped = true
                        return false
                    }
                    continue
                }
                nearest = NearestHit(dist: dist, line: lineFrag, frame: frame, frag: frag)
            }
            return true
        }
        let startsDoc = location.compare(cm.documentRange.location) != .orderedDescending
        guard let hit = nearest, startsDoc || firstMinY.map({ point.y >= $0 }) == true,
              !stopped || point.y <= lastMaxY else { return (nil, visited) }
        let elemLoc = cm.offset(from: cm.documentRange.location, to: hit.frag.rangeInElement.location)
        let local = CGPoint(x: point.x - hit.frame.minX, y: point.y - hit.frame.minY)
        let lineRange = hit.line.characterRange, raw = hit.line.characterIndex(for: local)
        let attr = hit.line.attributedString
        var idx = raw
        if raw >= lineRange.location, raw < NSMaxRange(lineRange), raw < attr.length,
           (attr.string as NSString).character(at: raw) == 0x0009
        {
            let lo = hit.line.locationForCharacter(at: raw).x, hi = hit.line.locationForCharacter(at: raw + 1).x
            if hi > lo, local.x >= (lo + hi) / 2 { idx = raw + 1 }
        }
        return (elemLoc + min(max(idx, lineRange.location), NSMaxRange(lineRange)), visited)
    }
}
