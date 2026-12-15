from pathlib import Path

folder = Path('ab/Packages/EditorKit/Sources/EditorKit')

def change(name, old, new):
    path = folder / (name + '.swift')
    source = path.read_text()
    assert source.count(old) == 1, old
    path.write_text(source.replace(old, new))

change('EditorHighlightScheduler', 'import MarkdownCore', '''import MarkdownCore

enum ReviewSwitches {
    static let flags = ProcessInfo.processInfo.environment["REVIEW_384"] ?? ""
    static let trim = flags.contains("T")
    static let cache = flags.contains("C")
    static let merge = flags.contains("M")
    static let style = flags.contains("P")
}''')
change('MarkdownEditorView', 'scheduleHighlight(localEdit: newValue)', 'scheduleHighlight(localEdit: ReviewSwitches.merge ? newValue : nil)')
change('MarkdownEditorView', 'if highlightViewport.visibleRange != nil,', 'if ReviewSwitches.merge, highlightViewport.visibleRange != nil,')
change('MarkdownTextViewCoordinator+SourceSync', 'storage.flatMap { nativeSourceCache.copy(from: $0) }', '''storage.flatMap {
            ReviewSwitches.cache ? nativeSourceCache.copy(from: $0) : ExactSourceText.nativeCopy(of: $0.mutableString)
        }''')
apply = 'MarkdownTextView+HighlightApply'
change(apply, 'let matchesStart =', 'if !ReviewSwitches.trim && first != range { return range }\n        let matchesStart =')
change(apply, 'in: textStorage, textView: textView)', 'in: textStorage, textView: textView, style: ReviewSwitches.style && styledText.foldPlan == nil ? textView.defaultParagraphStyle : nil)')
change(apply, 'textView: STTextView\n    ) {', 'textView: STTextView, style: NSParagraphStyle?\n    ) {')
change(apply, 'if let changed = changedAttributeRange', '''var attributes = attributes
            if let style, attributes[.paragraphStyle] == nil { attributes[.paragraphStyle] = style }
            if let changed = changedAttributeRange''')
