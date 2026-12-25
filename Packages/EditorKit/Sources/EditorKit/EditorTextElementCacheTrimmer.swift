import AppKit
import STTextView

/// Releases TextKit 2's cached text elements below the viewport once scrolling settles.
///
/// Tracks `highestPotentiallyCachedOffset`: after an initial pass trims the tail down to
/// `keepEnd`, sustained typing at the top schedules zero idle trim tasks until scrolling
/// or selection actually moves deeper into the document.
@MainActor
final class EditorTextElementCacheTrimmer {
    static let settleNanoseconds: UInt64 = 400_000_000
    static let chunkLength = 32768
    static let minimumTrimLength = 32768

    private var task: Task<Void, Never>?
    /// `nil` until a trim pass completes (covers elements cached before the trimmer observed them).
    private var highestPotentiallyCachedOffset: Int?
    private(set) var trimmedLength = 0
    var probeHandler: ((String, NSRange?) -> Void)?

    deinit { task?.cancel() }

    func reset() {
        task?.cancel()
        task = nil
        highestPotentiallyCachedOffset = nil
    }

    func visibleRangeDidChange(_ visibleRange: NSRange, in textView: STTextView, canTrim: @escaping () -> Bool) {
        if hasNoTrimWork(for: visibleRange, in: textView) {
            task?.cancel()
            task = nil
            return
        }
        task?.cancel()
        probeHandler?("schedule", visibleRange)
        task = Task { [weak self, weak textView] in
            await self?.runTrimLoop(visibleRange: visibleRange, textView: textView, canTrim: canTrim)
        }
    }

    private func hasNoTrimWork(for visibleRange: NSRange, in textView: STTextView) -> Bool {
        guard visibleRange.location != NSNotFound, let high = highestPotentiallyCachedOffset else { return false }
        let storageLength = MarkdownTextView.textStorage(of: textView)?.length ?? 0
        let keepEnd = min(storageLength, NSMaxRange(visibleRange) + max(visibleRange.length, 8192))
        let sel = textView.selectedRange()
        let selEnd = sel.location != NSNotFound ? min(storageLength, NSMaxRange(sel) + 8192) : 0
        let updatedHigh = min(storageLength, max(high, keepEnd, selEnd))
        highestPotentiallyCachedOffset = updatedHigh
        return updatedHigh - keepEnd < Self.minimumTrimLength
    }

    private func runTrimLoop(visibleRange: NSRange, textView: STTextView?, canTrim: @escaping () -> Bool) async {
        do {
            try await Task.sleep(nanoseconds: Self.settleNanoseconds)
            probeHandler?("start", visibleRange)
            let initialLength = textView.flatMap { MarkdownTextView.textStorage(of: $0)?.length } ?? 0
            var end = min(initialLength, highestPotentiallyCachedOffset ?? initialLength)
            var highestRemaining = 0
            while let textView, let range = Self.nextChunk(below: visibleRange, endingAt: end, in: textView) {
                probeHandler?("trim", range)
                guard canTrim(),
                      let protectedRange = Self.protectedChunk(range, in: textView),
                      Self.trim(protectedRange, in: textView)
                else {
                    probeHandler?("refused", range)
                    return
                }
                if NSMaxRange(protectedRange) < end { highestRemaining = max(highestRemaining, end) }
                trimmedLength += protectedRange.length
                probeHandler?("trimmed", protectedRange)
                end = protectedRange.location
                try await Task.sleep(nanoseconds: 1_000_000)
            }
            if let textView {
                let liveLen = MarkdownTextView.textStorage(of: textView)?.length ?? 0
                let keepEnd = min(liveLen, NSMaxRange(visibleRange) + max(visibleRange.length, 8192))
                highestPotentiallyCachedOffset = max(keepEnd, highestRemaining)
            }
            probeHandler?("complete", visibleRange)
        } catch {
            probeHandler?("cancelled", visibleRange)
        }
    }

    func cancel() {
        probeHandler?("cancel", nil)
        task?.cancel()
        task = nil
    }

    static func nextChunk(below visibleRange: NSRange, endingAt end: Int, in textView: STTextView) -> NSRange? {
        guard let length = MarkdownTextView.textStorage(of: textView)?.length,
              visibleRange.location != NSNotFound
        else { return nil }
        let keepEnd = min(length, NSMaxRange(visibleRange) + max(visibleRange.length, 8192))
        let end = min(end, length)
        guard end - keepEnd >= (end == length ? minimumTrimLength : 1) else { return nil }
        let start = max(keepEnd, end - chunkLength)
        return NSRange(location: start, length: end - start)
    }

    static func protectedChunk(_ range: NSRange, in textView: STTextView) -> NSRange? {
        guard let textStorage = MarkdownTextView.textStorage(of: textView),
              let viewport = textView.textLayoutManager.textViewportLayoutController.viewportRange,
              !viewport.isEmpty
        else { return nil }
        let length = textStorage.length
        guard range.location >= 0, range.length > 0,
              range.location <= length, range.length <= length - range.location
        else { return nil }
        let content = textView.textContentManager
        let docStart = content.documentRange.location
        let vpStart = content.offset(from: docStart, to: viewport.location)
        let vpEnd = content.offset(from: docStart, to: viewport.endLocation)
        guard vpStart != NSNotFound, vpEnd != NSNotFound, vpStart >= 0, vpEnd > vpStart, vpEnd <= length else {
            return nil
        }
        let keepEnd = min(length, vpEnd + max(vpEnd - vpStart, 8192))
        let end = NSMaxRange(range)
        guard end - keepEnd >= (end == length ? minimumTrimLength : 1) else { return nil }
        let start = max(range.location, end - chunkLength, keepEnd)
        let sel = textView.selectedRange()
        if sel.location != NSNotFound {
            guard sel.location >= 0, sel.length >= 0, sel.location <= length, sel.length <= length - sel.location else {
                return nil
            }
            let paragraphs = textStorage.mutableString.paragraphRange(for: sel)
            let pStart = max(0, paragraphs.location - 8192)
            let pEnd = min(length, NSMaxRange(paragraphs) + 8192)
            if end > pEnd {
                let suffixStart = max(start, pEnd)
                return NSRange(location: suffixStart, length: end - suffixStart)
            }
            if end > pStart {
                guard pStart > keepEnd else { return nil }
                let precedingStart = max(keepEnd, pStart - chunkLength)
                return NSRange(location: precedingStart, length: pStart - precedingStart)
            }
        }
        return NSRange(location: start, length: end - start)
    }

    @discardableResult
    static func trim(_ range: NSRange, in textView: STTextView) -> Bool {
        guard !textView.hasMarkedText(),
              let textStorage = MarkdownTextView.textStorage(of: textView),
              textStorage.editedMask.isEmpty,
              NSMaxRange(range) <= textStorage.length
        else { return false }
        textStorage.beginEditing()
        textStorage.edited(.editedAttributes, range: range, changeInLength: 0)
        textStorage.endEditing()
        return true
    }
}
