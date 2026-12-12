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

/// Format ▸ Line Breaks: the quick switch for Settings › Preview › Line breaks
/// (project-reference.md §11). The conversion commands join this submenu later.
///
/// Its own observed view, like `ThemeMenus`, so a preference publish refreshes only this
/// submenu. The setting is app-global, so it stays enabled with no document open.
struct LineBreakMenu: View {
    @ObservedObject var preferences: PlainsongPreferences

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
        }
    }
}
