internal import SourceTextBuffers
import Foundation

/// User-facing text metrics for the current document contents.
public struct TextStatistics: Sendable, Equatable {
    public let characterCount: Int, wordCount: Int, lineCount: Int

    public init(text: String) {
        self.init(text: text, isCancelled: { false })
    }

    static func countUnlessCancelled(_ text: String) -> Self? {
        guard !Task.isCancelled else { return nil }
        let counts = Self(text: nativeSource(text), isCancelled: { Task.isCancelled })
        return Task.isCancelled ? nil : counts
    }

    /// The iOS editor publishes its text storage string, which Swift reads on the bridged
    /// (foreign) path. Counting a native copy of 1 MiB of Traditional Chinese took 102 ms
    /// instead of 155 ms (docs/perf/2026-11-18-ios-edit-statistics.md). An unpaired
    /// surrogate has no exact native copy, so that text is counted as it is.
    static func nativeSource(_ text: String) -> String {
        text.utf8.withContiguousStorageIfAvailable { _ in true } == true
            ? text : (ExactSourceText.nativeCopy(of: text as NSString) ?? text)
    }

    private init(text: String, isCancelled: @escaping () -> Bool) {
        if let ascii = text.utf8.withContiguousStorageIfAvailable({ bytes -> plainsong_ascii_stats_t? in
            plainsong_is_ascii(bytes.baseAddress, bytes.count)
                ? plainsong_ascii_stats(bytes.baseAddress, bytes.count)
                : nil
        }) ?? nil {
            characterCount = ascii.characters
            wordCount = ascii.words
            lineCount = ascii.lines
            return
        }
        var characters = 0, lines = 1, words = 0
        for ch in text {
            characters += 1
            if ch.isNewline { lines += 1 }
            if characters.isMultiple(of: 4096), isCancelled() { break }
        }
        characterCount = characters
        lineCount = lines
        if !isCancelled() {
            text.enumerateSubstrings(in: text.startIndex ..< text.endIndex, options: [
                .byWords,
                .substringNotRequired,
            ]) { _, _, _, stop in
                words += 1
                if words.isMultiple(of: 256), isCancelled() { stop = true }
            }
        }
        wordCount = words
    }
}
