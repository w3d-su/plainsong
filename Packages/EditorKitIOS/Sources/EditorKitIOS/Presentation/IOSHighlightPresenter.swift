import MarkdownCore
import SyntaxKit
import UIKit

typealias IOSHighlightScheduler = HighlightScheduler

enum IOSSyntaxAttribute {
    static let key = NSAttributedString.Key("app.plainsong.ios.syntax")
    static func token(for kind: MarkdownSyntaxToken.Kind) -> String {
        if case let .headingText(level) = kind { return "headingText:\(level)" }
        return String(describing: kind)
    }
}

enum IOSViewport {
    /// UTF-16 units reported as visible before TextKit has laid out a viewport.
    static let unlaidOutFallbackLength = 8 * 1024

    @MainActor
    static func visibleUTF16Range(in textView: IOSMarkdownTextView) -> NSRange {
        let len = textView.textStorage.length
        if let override = textView.viewportOverride { return override.clipped(toUTF16Length: len) }
        if len > 0, let layout = textView.textLayoutManager, let content = layout.textContentManager,
           let vp = layout.textViewportLayoutController.viewportRange
        {
            let origin = content.documentRange.location
            let start = content.offset(from: origin, to: vp.location)
            let end = content.offset(from: origin, to: vp.endLocation)
            if start >= 0, end >= start { return NSRange(start, end - start).clipped(toUTF16Length: len) }
        }
        // No layout yet (first open, or an empty viewport). A whole-document range
        // here made the first highlight tokenize and repaint all of a 1 MB file.
        return fallbackRange(in: textView.textStorage.mutableString, limit: unlaidOutFallbackLength)
    }

    static func contains(_ outer: NSRange, _ inner: NSRange) -> Bool {
        outer.fits(inUTF16Length: .max) && inner.fits(inUTF16Length: .max)
            && inner.location >= outer.location && inner.location - outer.location <= outer.length - inner.length
    }

    /// The first `limit` UTF-16 units, shortened by one when that would split a surrogate pair.
    static func fallbackRange(in source: NSString, limit: Int) -> NSRange {
        var len = min(source.length, max(limit, 0))
        if len > 0, len < source.length, UTF16.isLeadSurrogate(source.character(at: len - 1)) { len -= 1 }
        return NSRange(0, len)
    }
}

extension IOSSourceEditorController {
    func scheduleHighlight() {
        guard isHostAlive, isContentVisible, installation != nil, syntaxTokenizer != nil,
              textView.markedTextRange == nil else { return }
        scheduler.restart { [weak self] epoch in await self?.performHighlight(epoch: epoch) }
    }

    func raisePresentationFloor() {
        presentationGeneration &+= 1
        presentationFloor = presentationGeneration
        scheduler.invalidateInFlight()
    }

    private func performHighlight(epoch: UInt64) async {
        guard isHostAlive, epoch == scheduler.epoch, let tokenizer = syntaxTokenizer,
              let cur = installation, textView.markedTextRange == nil else { return }
        let len = textView.textStorage.length, vis = IOSViewport.visibleUTF16Range(in: textView)
        let isExplicit = textView.viewportOverride != nil
        let raw = isExplicit ? vis : HighlightViewportWindow.padded(vis.clipped(toUTF16Length: len))
        let requested = len > 0 ? NSRange(raw.location, max(0, min(len, NSMaxRange(raw)) - raw.location)) : NSRange(
            0,
            0
        )
        guard requested.fits(inUTF16Length: len) else { return }
        presentationGeneration &+= 1
        let gen = presentationGeneration, docID = cur.identity.rawValue, themeID = theme.identifier
        guard gen >= presentationFloor else { return }
        let src = ExactSourceText.nativeCopy(of: textView.textStorage.mutableString) ?? textView.textStorage.string
        let req = SyntaxRequest(
            requestID: UUID(), version: cur.session.version, source: src,
            fileKind: cur.session.fileKind, visibleRange: requested
        )
        guard let res = try? await tokenizer.tokens(for: req), !Task.isCancelled,
              isHostAlive, epoch == scheduler.epoch, gen >= presentationFloor, gen == presentationGeneration,
              themeID == theme.identifier, installation?.identity.rawValue == docID,
              installation?.session.version == res.version, textView.markedTextRange == nil,
              res.requestID == req.requestID, res.version == req.version else { return }
        let vp = IOSViewport.visibleUTF16Range(in: textView)
        guard isExplicit ? vp == req.visibleRange : IOSViewport.contains(res.coveredRange, vp),
              let expected = (req.source as NSString).utf16Substring(res.coveredRange) else { return }
        if IOSHighlightPresenter.apply(
            tokens: res.tokens, coveredRange: res.coveredRange,
            expectedFragment: expected, theme: theme, to: textView
        ) {
            coveredHighlightWindow = res.coveredRange
            onHighlightApplied?(res.version)
        }
    }
}

@MainActor
enum IOSHighlightPresenter {
    private typealias Run = (range: NSRange, kind: MarkdownSyntaxToken.Kind)

    /// Applies syntax tokens via run diffing so unchanged paragraphs skip re-typesetting.
    static func apply(
        tokens: [MarkdownSyntaxToken], coveredRange: NSRange,
        expectedFragment: String, theme: IOSEditorTheme, to textView: IOSMarkdownTextView
    ) -> Bool {
        let storage = textView.textStorage
        guard textView.markedTextRange == nil, let fragment = storage.mutableString.utf16Substring(coveredRange),
              ExactSourceText.matches(fragment, expectedFragment) else { return false }
        let typing = textView.typingAttributes
        defer { textView.typingAttributes = typing }
        textView.preservingViewport(suppressUndo: true) {
            let paint: (UIColor) -> UIColor = { textView.editor?.resolvedAppearanceColor($0) ?? $0 }
            let base: [NSAttributedString.Key: Any] = [.font: theme.baseFont, .foregroundColor: paint(theme.baseColor)]
            let key = IOSSyntaxAttribute.key
            var editing = false, cursor = coveredRange.location
            for (range, kind) in flattenedRuns(tokens: tokens, coveredRange: coveredRange) {
                if range.location > cursor {
                    let gap = NSRange(cursor, range.location - cursor)
                    storage.restyle(gap, style: base, clearOwned: true, editing: &editing)
                }
                let id = IOSSyntaxAttribute.token(for: kind)
                let color = paint(theme.color(for: kind)), font = theme.font(for: kind)
                if !matchesSyntax(in: range, storage: storage, tokenID: id, color: color, font: font) {
                    if !editing {
                        storage.beginEditing()
                        editing = true
                    }
                    storage.addAttributes([key: id, .foregroundColor: color, .font: font], range: range)
                }
                cursor = NSMaxRange(range)
            }
            let end = NSMaxRange(coveredRange)
            if end > cursor {
                storage.restyle(NSRange(cursor, end - cursor), style: base, clearOwned: true, editing: &editing)
            }
            if editing { storage.endEditing() }
        }
        return true
    }

    private static func flattenedRuns(tokens: [MarkdownSyntaxToken], coveredRange: NSRange) -> [Run] {
        var runs: [Run] = []
        runs.reserveCapacity(tokens.count)
        for token in tokens where token.range.fits(inUTF16Length: .max) {
            let clip = NSIntersectionRange(token.range, coveredRange)
            guard clip.length > 0 else { continue }
            if let last = runs.last, NSMaxRange(last.range) <= clip.location { runs.append((clip, token.kind)) } else {
                runs = mergeRun((clip, token.kind), into: runs)
            }
        }
        return runs
    }

    private static func mergeRun(_ incoming: Run, into runs: [Run]) -> [Run] {
        let lo = incoming.range.location, hi = NSMaxRange(incoming.range)
        var next: [Run] = [], inserted = false
        next.reserveCapacity(runs.count + 2)
        for old in runs {
            let start = old.range.location, end = NSMaxRange(old.range)
            if end <= lo {
                next.append(old)
                continue
            }
            if start < lo { next.append((NSRange(start, lo - start), old.kind)) }
            if !inserted {
                next.append(incoming)
                inserted = true
            }
            if start >= hi { next.append(old) } else if end > hi { next.append((NSRange(hi, end - hi), old.kind)) }
        }
        if !inserted { next.append(incoming) }
        return next
    }

    private static func matchesSyntax(
        in range: NSRange, storage: NSTextStorage, tokenID: String, color: UIColor, font: UIFont
    ) -> Bool {
        var eff = NSRange(NSNotFound, 0)
        let at = storage.attributes(at: range.location, longestEffectiveRange: &eff, in: range)
        return eff == range && (at[IOSSyntaxAttribute.key] as? String) == tokenID
            && (at[.foregroundColor] as? UIColor)?.isEqual(color) == true && (at[.font] as? UIFont)?
            .isEqual(font) == true
    }
}

extension NSTextStorage {
    func restyle(_ range: NSRange, style: [NSAttributedString.Key: Any], clearOwned: Bool, editing: inout Bool) {
        guard range.length > 0, range.fits(inUTF16Length: length) else { return }
        var targets: [NSRange] = []
        enumerateAttribute(IOSSyntaxAttribute.key, in: range) { val, sub, _ in
            if clearOwned ? (val != nil) : (val == nil) { targets.append(sub) }
        }
        guard !targets.isEmpty else { return }
        if !editing {
            beginEditing()
            editing = true
        }
        for sub in targets {
            if clearOwned { removeAttribute(IOSSyntaxAttribute.key, range: sub) }
            addAttributes(style, range: sub)
        }
    }
}
