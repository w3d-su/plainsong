import AppKit
import STTextView

private struct MarkedTextSnapshot {
    let range: NSRange
    let markedText: String
    let fullText: String
}

extension MarkdownSTTextView {
    override func keyDown(with event: NSEvent) {
        if Self.shouldReserveMarkedTextKeyForInputContext(event, hasMarkedText: hasMarkedText()) {
            let markedSnapshot = markedTextSnapshot()
            if let inputContext {
                inputUndo.perform { _ = inputContext.handleEvent(event) }
                restoreMarkedTextIfInputContextDiscarded(markedSnapshot, after: event)
            }
            return
        }

        inputUndo.perform { super.keyDown(with: event) }
    }

    private func markedTextSnapshot() -> MarkedTextSnapshot? {
        let range = markedRange()
        guard range.location != NSNotFound,
              let fullText = plainText(),
              let markedText = markedTextPlainString(in: range)
        else {
            return nil
        }

        return MarkedTextSnapshot(range: range, markedText: markedText, fullText: fullText)
    }

    private func restoreMarkedTextIfInputContextDiscarded(_ snapshot: MarkedTextSnapshot?, after event: NSEvent) {
        guard isEditable, let snapshot,
              !hasMarkedText(),
              let currentText = plainText(),
              let replacementLength = discardedReplacementLength(
                  currentText: currentText,
                  snapshot: snapshot,
                  event: event
              )
        else {
            return
        }

        let replacementRange = NSRange(location: snapshot.range.location, length: replacementLength)
        textSelection = replacementRange
        guard !snapshot.markedText.isEmpty else {
            return
        }

        insertNativeText(snapshot.markedText, replacementRange: replacementRange)
    }

    private func discardedReplacementLength(
        currentText: String,
        snapshot: MarkedTextSnapshot,
        event: NSEvent
    ) -> Int? {
        Self.discardedReplacementLength(
            currentText: currentText,
            fullText: snapshot.fullText,
            markedRange: snapshot.range,
            strayReplacements: Self.strayReplacementStrings(forReservedMarkedTextKey: event)
        )
    }

    /// The length of what replaced the marked text when the input context dropped it, or nil
    /// when the text changed in any other way. A normal commit differs in length or in the
    /// replaced units, so those are checked before any copy of the document is built.
    static func discardedReplacementLength(
        currentText: String,
        fullText: String,
        markedRange: NSRange,
        strayReplacements: [String]
    ) -> Int? {
        let current = currentText as NSString
        let lengthWithoutMarkedText = (fullText as NSString).length - markedRange.length
        for replacement in [""] + strayReplacements {
            let replacementRange = NSRange(location: markedRange.location, length: replacement.utf16.count)
            guard current.length == lengthWithoutMarkedText + replacementRange.length,
                  NSMaxRange(replacementRange) <= current.length,
                  current.substring(with: replacementRange) == replacement,
                  let expected = fullText.replacing(range: markedRange, with: replacement),
                  expected == currentText
            else {
                continue
            }
            return replacementRange.length
        }

        return nil
    }

    private static func strayReplacementStrings(forReservedMarkedTextKey event: NSEvent) -> [String] {
        switch event.keyCode {
        case 36, 76:
            ["\n", "\r"]
        case 49:
            [" "]
        default:
            []
        }
    }

    private func markedTextPlainString(in range: NSRange) -> String? {
        guard let textStorage = (textContentManager as? NSTextContentStorage)?.textStorage,
              range.location >= 0,
              NSMaxRange(range) <= textStorage.length
        else {
            return nil
        }

        return (textStorage.string as NSString).substring(with: range)
    }

    private func plainText() -> String? {
        (textContentManager as? NSTextContentStorage)?.textStorage?.string
    }

    static func shouldReserveMarkedTextKeyForInputContext(_ event: NSEvent, hasMarkedText: Bool) -> Bool {
        guard event.type == .keyDown,
              hasMarkedText,
              event.modifierFlags.isDisjoint(with: [.command, .control, .option])
        else {
            return false
        }

        let imeSelectionKeys: Set<UInt16> = [36, 49, 76]
        return imeSelectionKeys.contains(event.keyCode)
    }
}

private extension String {
    func replacing(range: NSRange, with replacement: String) -> String? {
        let nsString = self as NSString
        guard range.location >= 0,
              NSMaxRange(range) <= nsString.length
        else {
            return nil
        }

        return nsString.replacingCharacters(in: range, with: replacement)
    }
}
