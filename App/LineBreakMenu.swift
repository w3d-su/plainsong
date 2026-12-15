import EditorKit
import MarkdownCore
import PreviewKit
import SwiftUI

extension PreviewLineBreaks {
    var displayName: String {
        switch self {
        case .standard:
            "Standard Markdown"
        case .preserve:
            "Preserve Single Line Breaks"
        }
    }
}

extension LineBreakConversionOperation {
    /// Format ▸ Line Breaks titles. Each opens the confirmation sheet, hence the ellipsis.
    var menuTitle: String {
        switch self {
        case .softToHard:
            "Convert Soft Breaks to Hard Breaks…"
        case .hardToSoft:
            "Convert Hard Breaks to Soft Breaks…"
        case .softToParagraphs:
            "Convert Soft Breaks to Paragraphs…"
        }
    }
}

/// Format ▸ Line Breaks: the quick switch for Settings › Preview › Line breaks
/// (project-reference.md §11), then the source conversions (§6.3).
///
/// Its own observed view, like `ThemeMenus`, so a preference publish refreshes only this
/// submenu. The setting is app-global, so it stays enabled with no document open. The
/// conversions need a document in the key workspace window, like the other Format
/// commands; the focused editor refuses them during IME composition (§6.3).
struct LineBreakMenu: View {
    @ObservedObject var preferences: PlainsongPreferences
    let hasOpenDocument: Bool

    var body: some View {
        Menu("Line Breaks") {
            Picker("Show Single Line Breaks", selection: Binding(
                get: { preferences.previewLineBreaks },
                set: { preferences.setPreviewLineBreaks($0) }
            )) {
                ForEach(PreviewLineBreaks.allCases, id: \.self) { lineBreaks in
                    Text(lineBreaks.displayName).tag(lineBreaks)
                }
            }
            .pickerStyle(.inline)

            Divider()

            // No shortcuts: infrequent commands that open a sheet (owner, 2026-12-12).
            ForEach(LineBreakConversionOperation.allCases, id: \.self) { operation in
                Button(operation.menuTitle) {
                    EditorCommandDispatcher.performLineBreakConversion(operation)
                }
                .disabled(!hasOpenDocument)
            }
        }
    }
}
