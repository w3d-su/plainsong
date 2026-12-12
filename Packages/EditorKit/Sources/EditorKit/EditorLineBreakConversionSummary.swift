import AppKit
import MarkdownCore

/// What the Format ▸ Line Breaks confirmation sheet says about a planned conversion
/// (project-reference.md §6.3): how many line breaks change, and which ones stay as they
/// are and why. Pure, so the copy is tested without presenting the sheet.
struct EditorLineBreakConversionSummary: Equatable {
    struct SkippedLine: Equatable {
        /// 1-based number of the line whose line break was left alone.
        let lineNumber: Int
        let reason: LineBreakConversionSkip.Reason
    }

    let operation: LineBreakConversionOperation
    let isSelection: Bool
    let convertedCount: Int
    let skippedCount: Int
    let skippedLines: [SkippedLine]
    private static let skippedLineLimit = 100

    init(conversion: LineBreakConversion, scope: LineBreakConversionScope, source: String) {
        operation = conversion.operation
        if case .selection = scope {
            isSelection = true
        } else {
            isSelection = false
        }
        convertedCount = conversion.convertedLineBreakCount
        skippedCount = conversion.skippedLineBreaks.count
        let skipped = conversion.skippedLineBreaks.prefix(Self.skippedLineLimit)
        let lineNumbers = Self.lineNumbers(for: skipped.map(\.location), in: source)
        skippedLines = zip(skipped, lineNumbers).map { skip, lineNumber in
            SkippedLine(lineNumber: lineNumber, reason: skip.reason)
        }
    }

    /// False when nothing would change: the sheet then only explains, with one OK button.
    var confirmsConversion: Bool {
        convertedCount > 0
    }

    var messageText: String {
        guard confirmsConversion else {
            return "No \(sourceKind) line breaks to convert"
        }
        let count = convertedCount
        let target = count == 1 ? "a \(targetKind)" : targetKind + "s"
        return "Convert \(count) \(sourceKind) line \(count == 1 ? "break" : "breaks") to \(target)?"
    }

    var informativeText: String {
        var sentences: [String] = []
        if confirmsConversion {
            sentences.append(effectSentence)
        } else {
            sentences.append("Nothing in \(scopeName) will change.")
        }
        if skippedCount > 0 {
            let count = skippedCount
            let breaks = count == 1 ? "1 line break" : "\(count) line breaks"
            sentences.append(confirmsConversion
                ? "\(breaks) will stay as \(count == 1 ? "it is" : "they are"):"
                : "\(breaks) can’t be converted:")
        }
        return sentences.joined(separator: " ")
    }

    var skippedLineDescriptions: [String] {
        var rows = skippedLines.map { "Line \($0.lineNumber): \(Self.description(of: $0.reason))" }
        let remaining = skippedCount - rows.count
        if remaining > 0 {
            rows.append("… and \(remaining) more skipped line \(remaining == 1 ? "break" : "breaks")")
        }
        return rows
    }

    static func description(of reason: LineBreakConversionSkip.Reason) -> String {
        switch reason {
        case .inlineSyntax:
            "inside or next to inline syntax such as code, math, HTML, a link or emphasis"
        case .blockStructure:
            "converting it would start or end a block such as a list item, quote or heading"
        }
    }

    private var scopeName: String {
        isSelection ? "the selection" : "this document"
    }

    private var sourceKind: String {
        operation == .hardToSoft ? "hard" : "soft"
    }

    private var targetKind: String {
        switch operation {
        case .softToHard: "hard line break"
        case .hardToSoft: "soft line break"
        case .softToParagraphs: "paragraph break"
        }
    }

    private var effectSentence: String {
        let each = convertedCount == 1 ? "The" : "Each"
        switch operation {
        case .softToHard:
            return "\(each) soft line break in \(scopeName) gets a backslash (\\) at the end of its line."
        case .hardToSoft:
            return "\(each) hard line break in \(scopeName) loses its trailing backslash or spaces."
        case .softToParagraphs:
            let line = convertedCount == 1 ? "the next line starts" : "each line starts"
            return "A blank line goes in at \(each.lowercased()) soft line break in \(scopeName), "
                + "so \(line) a new paragraph."
        }
    }

    /// 1-based line numbers of UTF-16 `locations`, counting `\n`, `\r\n` and `\r` once
    /// each, as the conversion engine reads line endings. One pass over the source.
    static func lineNumbers(for locations: [Int], in source: String) -> [Int] {
        let order = locations.indices.sorted { locations[$0] < locations[$1] }
        var result = Array(repeating: 1, count: locations.count)
        var units = source.utf16.makeIterator()
        var offset = 0
        var line = 1
        var previousWasCarriageReturn = false
        for index in order {
            while offset < locations[index], let unit = units.next() {
                switch unit {
                case 0x0A:
                    if !previousWasCarriageReturn {
                        line += 1
                    }
                    previousWasCarriageReturn = false
                case 0x0D:
                    line += 1
                    previousWasCarriageReturn = true
                default:
                    previousWasCarriageReturn = false
                }
                offset += 1
            }
            result[index] = line
        }
        return result
    }
}

/// Shows the confirmation for a planned conversion and reports whether to apply it.
@MainActor
protocol EditorLineBreakConversionPresenting: AnyObject {
    func present(
        _ summary: EditorLineBreakConversionSummary,
        in window: NSWindow?,
        completion: @escaping @MainActor (_ confirmed: Bool) -> Void
    )
}

/// The production sheet: an alert attached to the editor's window (macOS HIG; Typora has
/// no equivalent command), with Convert as the default button and Cancel on Escape.
@MainActor
final class EditorLineBreakConversionAlertPresenter: EditorLineBreakConversionPresenting {
    static let convertButtonTitle = "Convert"
    static let skippedListAccessibilityLabel = "Line breaks that stay as they are"

    func present(
        _ summary: EditorLineBreakConversionSummary,
        in window: NSWindow?,
        completion: @escaping @MainActor (_ confirmed: Bool) -> Void
    ) {
        let alert = Self.makeAlert(summary)
        guard let window else {
            completion(summary.confirmsConversion && alert.runModal() == .alertFirstButtonReturn)
            return
        }
        alert.beginSheetModal(for: window) { response in
            MainActor.assumeIsolated {
                completion(summary.confirmsConversion && response == .alertFirstButtonReturn)
            }
        }
    }

    static func makeAlert(_ summary: EditorLineBreakConversionSummary) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = summary.messageText
        alert.informativeText = summary.informativeText
        if summary.confirmsConversion {
            alert.addButton(withTitle: convertButtonTitle)
            alert.addButton(withTitle: "Cancel")
        } else {
            alert.addButton(withTitle: "OK")
        }
        if !summary.skippedLines.isEmpty {
            alert.accessoryView = skippedList(summary.skippedLineDescriptions)
        }
        return alert
    }

    private static func skippedList(_ rows: [String]) -> NSView {
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 320, height: 160))
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .bezelBorder
        let textView = NSTextView(frame: NSRect(origin: .zero, size: scrollView.contentSize))
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        textView.textColor = .secondaryLabelColor
        textView.textContainerInset = NSSize(width: 2, height: 4)
        textView.isVerticallyResizable = true
        textView.minSize = .zero
        textView.textContainer?.widthTracksTextView = true
        textView.autoresizingMask = [.width]
        textView.string = rows.joined(separator: "\n")
        textView.setAccessibilityLabel(skippedListAccessibilityLabel)
        scrollView.documentView = textView
        if let container = textView.textContainer, let layout = textView.layoutManager {
            layout.ensureLayout(for: container)
            let height = ceil(layout.usedRect(for: container).height) + 2 * textView.textContainerInset.height
            let border = scrollView.frame.height - scrollView.contentSize.height
            scrollView.setFrameSize(NSSize(width: scrollView.frame.width, height: min(160, max(48, height + border))))
            textView.setFrameSize(NSSize(width: scrollView.contentSize.width, height: height))
        }
        return scrollView
    }
}
