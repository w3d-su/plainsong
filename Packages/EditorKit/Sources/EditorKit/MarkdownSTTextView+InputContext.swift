import AppKit
import MarkdownCore
import STTextView

// MARK: - Key Input & O(1) Input-Context Recovery

/// The marked text and a bounded slice on each side, so recovery never copies the document.
private struct MarkedTextLocalSnapshot {
    let range: NSRange, markedText: String, totalUTF16Length: Int, prefixSlice, suffixSlice: String
}

extension MarkdownSTTextView {
    override func keyDown(with event: NSEvent) {
        guard Self.shouldReserveMarkedTextKeyForInputContext(event, hasMarkedText: hasMarkedText()) else {
            inputUndo.perform { super.keyDown(with: event) }
            return
        }
        let snapshot = captureMarkedTextSnapshot()
        if let inputContext {
            inputUndo.perform { _ = inputContext.handleEvent(event) }
            restoreMarkedTextIfInputContextDiscarded(snapshot, after: event)
        }
    }

    static func shouldReserveMarkedTextKeyForInputContext(_ event: NSEvent, hasMarkedText: Bool) -> Bool {
        event.type == .keyDown && hasMarkedText && event.modifierFlags.isDisjoint(with: [.command, .control, .option])
            && (event.keyCode == 36 || event.keyCode == 49 || event.keyCode == 76)
    }

    /// Exact code-unit check retained for unit tests exercising stray input-context discard.
    static func discardedReplacementLength(
        currentText: String, fullText: String, markedRange: NSRange, strayReplacements: [String]
    ) -> Int? {
        let cur = currentText as NSString, full = fullText as NSString
        guard markedRange.location >= 0, NSMaxRange(markedRange) <= full.length else { return nil }
        let baseLen = full.length - markedRange.length
        for rep in [""] + strayReplacements {
            let repLen = rep.utf16.count, repRange = NSRange(markedRange.location, repLen)
            guard cur.length == baseLen + repLen, NSMaxRange(repRange) <= cur.length,
                  ExactSourceText.matches(cur.substring(with: repRange), rep),
                  ExactSourceText.matches(full.replacingCharacters(in: markedRange, with: rep), currentText)
            else { continue }
            return repLen
        }
        return nil
    }

    private func captureMarkedTextSnapshot() -> MarkedTextLocalSnapshot? {
        let range = markedRange()
        guard range.location != NSNotFound,
              let storage = (textContentManager as? NSTextContentStorage)?.textStorage?.mutableString,
              range.fits(inUTF16Length: storage.length) else { return nil }
        let preStart = max(0, range.location - 32), sufStart = NSMaxRange(range)
        let sufLen = min(32, storage.length - sufStart)
        return MarkedTextLocalSnapshot(
            range: range, markedText: storage.substring(with: range), totalUTF16Length: storage.length,
            prefixSlice: storage.substring(with: NSRange(preStart, range.location - preStart)),
            suffixSlice: storage.substring(with: NSRange(sufStart, sufLen))
        )
    }

    private func restoreMarkedTextIfInputContextDiscarded(_ snapshot: MarkedTextLocalSnapshot?, after event: NSEvent) {
        guard isEditable, let snap = snapshot, !hasMarkedText(),
              let storage = (textContentManager as? NSTextContentStorage)?.textStorage?.mutableString else { return }
        let strays: [String] = switch event.keyCode {
        case 49: [" "]
        case 36, 76: ["\n", "\r"]
        default: []
        }
        let baseLen = snap.totalUTF16Length - snap.range.length
        let preLen = (snap.prefixSlice as NSString).length, sufLen = (snap.suffixSlice as NSString).length
        guard let repLen = ([""] + strays).compactMap({ rep -> Int? in
            let len = rep.utf16.count
            guard storage.length == baseLen + len else { return nil }
            let repRange = NSRange(snap.range.location, len), preStart = snap.range.location - preLen
            let sufStart = NSMaxRange(repRange)
            guard preStart >= 0, NSMaxRange(repRange) <= storage.length, sufStart + sufLen <= storage.length,
                  ExactSourceText.matches(storage.substring(with: repRange), rep),
                  ExactSourceText.matches(storage.substring(with: NSRange(preStart, preLen)), snap.prefixSlice),
                  ExactSourceText.matches(storage.substring(with: NSRange(sufStart, sufLen)), snap.suffixSlice)
            else { return nil }
            return len
        }).first else { return }
        let repRange = NSRange(snap.range.location, repLen)
        textSelection = repRange
        if !snap.markedText.isEmpty { insertNativeText(snap.markedText, replacementRange: repRange) }
    }
}
