import MarkdownCore
import SwiftUI

/// Quiet bottom bar with document counts; the file type lives in the jump bar.
///
/// Observes the session itself: counts change while typing, and `AppState` does not republish them.
struct WorkspaceStatusBar: View {
    @ObservedObject var session: DocumentSession

    var body: some View {
        HStack(spacing: 6) {
            // Each label keeps one line in a narrow window; the column clips the overflow.
            Group {
                if let statistics = session.availableStatistics {
                    Text("\(statistics.lineCount) lines")
                    Text("·").foregroundStyle(.tertiary)
                    Text("\(statistics.wordCount) words")
                    Text("·").foregroundStyle(.tertiary)
                    Text("\(statistics.characterCount) characters")
                } else {
                    Text("Counting…")
                }
            }
            .fixedSize()
            Spacer()
        }
        .font(.caption)
        .monospacedDigit()
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .frame(height: 24)
        .accessibilityElement(children: .combine)
    }
}
