import MarkdownCore
import SwiftUI

/// Quiet bottom bar with document counts; the file type lives in the jump bar.
struct WorkspaceStatusBar: View {
    @Environment(\.workspaceTheme) private var theme
    let statistics: TextStatistics?

    var body: some View {
        HStack(spacing: 6) {
            if let statistics {
                Text("\(statistics.lineCount) lines")
                Text("·").foregroundStyle(.tertiary)
                Text("\(statistics.wordCount) words")
                Text("·").foregroundStyle(.tertiary)
                Text("\(statistics.characterCount) characters")
            } else {
                Text("Counting…")
            }
            Spacer()
                .frame(maxHeight: .infinity)
                .overlay(alignment: .trailing) {
                    if theme == .phosphorTide {
                        TideWaves(compact: true)
                            .frame(maxWidth: 122)
                    }
                }
                .clipped()
        }
        .font(.caption)
        .monospacedDigit()
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .frame(height: 24)
        .background { WorkspaceGlass() }
        .accessibilityElement(children: .combine)
    }
}
