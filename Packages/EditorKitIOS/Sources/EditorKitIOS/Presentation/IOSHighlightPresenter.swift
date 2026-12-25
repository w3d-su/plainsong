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
    static let unlaidOutFallbackLength = 8 * 1024

    @MainActor
    static func visibleUTF16Range(in textView: IOSMarkdownTextView) -> NSRange {
        let length = textView.textStorage.length
        if let override = textView.viewportOverride {
            return IOSTextRanges.clamped(override, length: length)
        }
        guard length > 0,
              let layoutManager = textView.textLayoutManager,
              let viewport = layoutManager.textViewportLayoutController.viewportRange,
              let range = IOSTextRanges.nsRange(for: viewport, content: layoutManager.textContentManager)
        else {
            return fallbackRange(in: textView.textStorage.mutableString, limit: unlaidOutFallbackLength)
        }
        return IOSTextRanges.clamped(range, length: length)
    }

    static func padded(_ range: NSRange, length: Int) -> NSRange {
        guard length > 0, range.location != NSNotFound, range.location >= 0, range.length >= 0 else {
            return NSRange(location: 0, length: 0)
        }
        let clamped = IOSTextRanges.clamped(range, length: length)
        let pad = max(1024, min(4096, clamped.length / 2))
        let start = max(0, clamped.location - pad)
        return NSRange(location: start, length: max(0, min(length, NSMaxRange(clamped) + pad) - start))
    }

    static func contains(_ outer: NSRange, _ inner: NSRange) -> Bool {
        outer.location != NSNotFound && inner.location != NSNotFound
            && outer.location >= 0 && outer.length >= 0
            && inner.location >= outer.location && inner.length >= 0
            && inner.location - outer.location <= outer.length - inner.length
    }

    static func fallbackRange(in source: NSString, limit: Int) -> NSRange {
        var length = min(source.length, max(limit, 0))
        if length > 0, length < source.length, UTF16.isLeadSurrogate(source.character(at: length - 1)) {
            length -= 1
        }
        return NSRange(location: 0, length: length)
    }
}

struct IOSHighlightContext: Sendable {
    let epoch: UInt64
    let request: SyntaxRequest
    let documentRawID: UUID
    let presentationGeneration: UInt64
    let themeID: String
    let isExplicitViewport: Bool
}

extension IOSSourceEditorController {
    func scheduleHighlight() {
        guard isHostAlive, isContentVisible, installation != nil, syntaxTokenizer != nil,
              textView.markedTextRange == nil
        else { return }
        scheduler.restart { [weak self] epoch in await self?.performHighlight(epoch: epoch) }
    }

    func raisePresentationFloor() {
        presentationGeneration &+= 1
        presentationFloor = presentationGeneration
        scheduler.invalidateInFlight()
    }

    private func performHighlight(epoch: UInt64) async {
        guard let tokenizer = syntaxTokenizer, let context = makeHighlightContext(epoch: epoch) else { return }
        guard let result = try? await tokenizer.tokens(for: context.request), !Task.isCancelled else { return }
        applyHighlight(result, context: context)
    }

    private func makeHighlightContext(epoch: UInt64) -> IOSHighlightContext? {
        guard isHostAlive, epoch == scheduler.epoch, let installation, textView.markedTextRange == nil else {
            return nil
        }
        let visible = IOSViewport.visibleUTF16Range(in: textView)
        let isExplicit = textView.viewportOverride != nil
        let requested = isExplicit ? visible : IOSViewport.padded(visible, length: textView.textStorage.length)
        guard requested.fits(inUTF16Length: textView.textStorage.length) else { return nil }
        presentationGeneration &+= 1
        let generation = presentationGeneration
        guard generation >= presentationFloor else { return nil }
        let request = SyntaxRequest(
            requestID: UUID(), version: installation.session.version, source: nativeSourceText(),
            fileKind: installation.session.fileKind, visibleRange: requested
        )
        return IOSHighlightContext(
            epoch: epoch, request: request, documentRawID: installation.identity.rawValue,
            presentationGeneration: generation, themeID: theme.identifier, isExplicitViewport: isExplicit
        )
    }

    private func applyHighlight(_ result: SyntaxResult, context: IOSHighlightContext) {
        guard isHostAlive, context.epoch == scheduler.epoch,
              context.presentationGeneration >= presentationFloor,
              context.presentationGeneration == presentationGeneration,
              context.themeID == theme.identifier,
              let installation, installation.identity.rawValue == context.documentRawID,
              installation.session.version == result.version,
              result.requestID == context.request.requestID, result.version == context.request.version,
              textView.markedTextRange == nil
        else { return }
        let currentViewport = IOSViewport.visibleUTF16Range(in: textView)
        guard context.isExplicitViewport
            ? currentViewport == context.request.visibleRange
            : IOSViewport.contains(result.coveredRange, currentViewport)
        else { return }
        guard let expected = IOSTextRanges.substring(context.request.source as NSString, range: result.coveredRange)
        else { return }
        if IOSHighlightPresenter.apply(
            tokens: result.tokens, coveredRange: result.coveredRange,
            expectedFragment: expected, theme: theme, to: textView
        ) {
            coveredHighlightWindow = result.coveredRange
            onHighlightApplied?(result.version)
        }
    }
}

@MainActor
enum IOSHighlightPresenter {
    /// Applies syntax tokens via run diffing so unchanged paragraphs skip re-typesetting.
    static func apply(
        tokens: [MarkdownSyntaxToken], coveredRange: NSRange,
        expectedFragment: String, theme: IOSEditorTheme, to textView: IOSMarkdownTextView
    ) -> Bool {
        guard textView.markedTextRange == nil else { return false }
        let storage = textView.textStorage
        guard let fragment = IOSTextRanges.substring(storage.mutableString, range: coveredRange),
              ExactSourceText.matches(fragment, expectedFragment)
        else { return false }

        let selected = textView.selectedRange
        let offset = textView.contentOffset
        let typing = textView.typingAttributes
        textView.suppressesUndoRegistration = true
        defer {
            textView.suppressesUndoRegistration = false
            if textView.selectedRange != selected { textView.selectedRange = selected }
            if textView.contentOffset != offset { textView.contentOffset = offset }
            textView.typingAttributes = typing
        }

        let runs = flattenedRuns(tokens: tokens, coveredRange: coveredRange)
        let baseColor = paintColor(theme.baseColor, on: textView)
        var editing = false
        let begin: () -> Void = { if !editing { storage.beginEditing(); editing = true } }
        var cursor = coveredRange.location
        for run in runs {
            if run.range.location > cursor {
                clearOwnedIfNeeded(
                    in: NSRange(location: cursor, length: run.range.location - cursor),
                    storage: storage, baseFont: theme.baseFont, baseColor: baseColor, begin: begin
                )
            }
            let tokenID = IOSSyntaxAttribute.token(for: run.kind)
            let color = paintColor(theme.color(for: run.kind), on: textView)
            let font = theme.font(for: run.kind)
            if !matchesSyntax(in: run.range, storage: storage, tokenID: tokenID, color: color, font: font) {
                begin()
                storage.addAttributes(
                    [IOSSyntaxAttribute.key: tokenID, .foregroundColor: color, .font: font],
                    range: run.range
                )
            }
            cursor = NSMaxRange(run.range)
        }
        let end = NSMaxRange(coveredRange)
        if cursor < end {
            clearOwnedIfNeeded(
                in: NSRange(location: cursor, length: end - cursor),
                storage: storage, baseFont: theme.baseFont, baseColor: baseColor, begin: begin
            )
        }
        if editing { storage.endEditing() }
        return true
    }

    static func clearOwnedAttributes(in range: NSRange, of textView: IOSMarkdownTextView, theme: IOSEditorTheme) {
        guard range.length > 0, range.fits(inUTF16Length: textView.textStorage.length) else { return }
        textView.suppressesUndoRegistration = true
        var editing = false
        clearOwnedIfNeeded(
            in: range, storage: textView.textStorage, baseFont: theme.baseFont,
            baseColor: paintColor(theme.baseColor, on: textView)
        ) { if !editing { textView.textStorage.beginEditing(); editing = true } }
        if editing { textView.textStorage.endEditing() }
        textView.suppressesUndoRegistration = false
    }

    private struct StyledRun { let range: NSRange; let kind: MarkdownSyntaxToken.Kind }

    private static func flattenedRuns(tokens: [MarkdownSyntaxToken], coveredRange: NSRange) -> [StyledRun] {
        var runs: [StyledRun] = []
        runs.reserveCapacity(tokens.count)
        for token in tokens {
            guard token.range.fits(inUTF16Length: Int.max) else { continue }
            let clip = NSIntersectionRange(token.range, coveredRange)
            guard clip.length > 0 else { continue }
            let incoming = StyledRun(range: clip, kind: token.kind)
            if let last = runs.last, NSMaxRange(last.range) <= clip.location {
                runs.append(incoming)
            } else {
                runs = mergeRun(incoming, into: runs)
            }
        }
        return runs
    }

    private static func mergeRun(_ incoming: StyledRun, into runs: [StyledRun]) -> [StyledRun] {
        let clipStart = incoming.range.location
        let clipEnd = NSMaxRange(incoming.range)
        var next: [StyledRun] = []
        next.reserveCapacity(runs.count + 2)
        var inserted = false
        for old in runs {
            let start = old.range.location
            let end = NSMaxRange(old.range)
            if end <= clipStart {
                next.append(old)
            } else if start >= clipEnd {
                if !inserted { next.append(incoming); inserted = true }
                next.append(old)
            } else {
                if start < clipStart {
                    next.append(StyledRun(range: NSRange(location: start, length: clipStart - start), kind: old.kind))
                }
                if !inserted { next.append(incoming); inserted = true }
                if end > clipEnd {
                    next.append(StyledRun(range: NSRange(location: clipEnd, length: end - clipEnd), kind: old.kind))
                }
            }
        }
        if !inserted { next.append(incoming) }
        return next
    }

    private static func matchesSyntax(
        in range: NSRange, storage: NSTextStorage, tokenID: String, color: UIColor, font: UIFont
    ) -> Bool {
        var eff = NSRange(location: NSNotFound, length: 0)
        let attrs = storage.attributes(at: range.location, longestEffectiveRange: &eff, in: range)
        return eff == range
            && (attrs[IOSSyntaxAttribute.key] as? String) == tokenID
            && (attrs[.foregroundColor] as? UIColor)?.isEqual(color) == true
            && (attrs[.font] as? UIFont)?.isEqual(font) == true
    }

    private static func clearOwnedIfNeeded(
        in range: NSRange, storage: NSTextStorage, baseFont: UIFont, baseColor: UIColor, begin: () -> Void
    ) {
        guard range.length > 0, range.fits(inUTF16Length: storage.length) else { return }
        var owned: [NSRange] = []
        storage.enumerateAttribute(IOSSyntaxAttribute.key, in: range) { value, attrRange, _ in
            if value != nil { owned.append(attrRange) }
        }
        guard !owned.isEmpty else { return }
        begin()
        let baseStyle: [NSAttributedString.Key: Any] = [.font: baseFont, .foregroundColor: baseColor]
        for range in owned {
            storage.removeAttribute(IOSSyntaxAttribute.key, range: range)
            storage.addAttributes(baseStyle, range: range)
        }
    }

    private static func paintColor(_ color: UIColor, on textView: IOSMarkdownTextView) -> UIColor {
        textView.editor?.resolvedAppearanceColor(color) ?? color
    }
}
