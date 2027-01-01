import AppKit
import MarkdownCore
import STTextView

@MainActor
enum EditorPerformanceProbe {
    struct TypingHotPathResult: Equatable {
        let iterations: Int, maxLatencyMilliseconds: Double, nativeInputMismatches: Int
    }

    struct VisibleRangeHighlightUpdateResult: Equatable {
        let elapsedMilliseconds: Double, highlightedRange: NSRange
        let didApplyHighlight: Bool, selectionAfterApply: NSRange
    }

    enum ProbeError: Error { case failedToEnableWYSIWYGZeroWidthFolding, missingTextRange, missingTextView }

    static func measureTypingHotPath(
        fixtureText: String, fileKind: FileKind, replacementString: String,
        expectedNativeInput: Bool, iterations: Int, fixturePrefix: String = ""
    ) throws -> TypingHotPathResult {
        let tv = STTextView(frame: .zero)
        tv.text = fixturePrefix + fixtureText
        tv.textSelection = NSRange(0, 0)
        guard let range = NSTextRange(tv.selectedRange(), in: tv.textContentManager)
        else { throw ProbeError.missingTextRange }
        let guardState = EditingBehaviorGuard()
        var maxMs = 0.0, mismatches = 0
        for _ in 0 ..< iterations {
            let start = CFAbsoluteTimeGetCurrent()
            let allow = EditingBehaviorsSupport.handleProposedChange(
                in: tv, affectedRange: range, replacementString: replacementString,
                fileKind: fileKind, editingGuard: guardState
            )
            maxMs = max(maxMs, (CFAbsoluteTimeGetCurrent() - start) * 1000)
            if allow != expectedNativeInput { mismatches += 1 }
        }
        return .init(iterations: iterations, maxLatencyMilliseconds: maxMs, nativeInputMismatches: mismatches)
    }

    static func measureVisibleRangeHighlightUpdate(
        fixtureText: String, fileKind: FileKind, visibleRange: NSRange, editLocation: Int, insertion: String,
        developmentPresentation: MarkdownEditorDevelopmentPresentation = .source,
        highlightService: MarkdownHighlightService = MarkdownHighlightService()
    ) async throws -> VisibleRangeHighlightUpdateResult {
        let fixture = fixtureText as NSString, editRange = NSRange(editLocation, 0).clamped(toLength: fixture.length)
        let edited = fixture.replacingCharacters(in: editRange, with: insertion)
        let editedLen = (edited as NSString).length
        let sel = NSRange(editRange.location + (insertion as NSString).length, 0).clamped(toLength: editedLen)
        let scroll = MarkdownSTTextView.scrollableTextView()
        scroll.frame = NSRect(x: 0, y: 0, width: 1200, height: 800)
        guard let tv = scroll.documentView as? MarkdownSTTextView else { throw ProbeError.missingTextView }
        tv.frame = scroll.bounds
        tv.text = edited
        tv.textSelection = sel
        if developmentPresentation.enablesInlineFoldReveal, !tv.setWYSIWYGZeroWidthFoldingEnabled(true) {
            throw ProbeError.failedToEnableWYSIWYGZeroWidthFolding
        }
        scroll.layoutSubtreeIfNeeded()
        let start = DispatchTime.now().uptimeNanoseconds, hl = MarkdownSyntaxHighlighter.self
        let res = await highlightService.highlight(
            edited, fileKind: fileKind, visibleRange: visibleRange.clamped(toLength: editedLen), theme: .standard,
            fontName: hl.systemMonospacedFontName, fontSize: hl.defaultFont.pointSize,
            developmentPresentation: developmentPresentation, selection: sel
        )
        let didApply = MarkdownTextView.applyHighlightedText(HighlightedText(revision: 1, result: res), to: tv)
        scroll.displayIfNeeded()
        let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        let selAfter = tv.selectedRange()
        return .init(
            elapsedMilliseconds: ms,
            highlightedRange: res.range,
            didApplyHighlight: didApply,
            selectionAfterApply: selAfter
        )
    }

    static func paintEditor(text: String, frame: NSRect = NSRect(x: 0, y: 0, width: 1200, height: 800)) throws {
        let scroll = MarkdownSTTextView.scrollableTextView()
        scroll.frame = frame
        guard let tv = scroll.documentView as? MarkdownSTTextView else { throw ProbeError.missingTextView }
        tv.frame = scroll.bounds
        tv.text = text
        scroll.layoutSubtreeIfNeeded()
        scroll.displayIfNeeded()
    }
}
