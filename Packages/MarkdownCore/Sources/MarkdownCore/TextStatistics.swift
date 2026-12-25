import Foundation
internal import SourceTextBuffers

/// User-facing text metrics for the current document contents.
public struct TextStatistics: Sendable, Equatable {
    public let characterCount: Int
    public let wordCount: Int
    public let lineCount: Int

    public init(text: String) {
        self.init(text: text, isCancelled: { false })
    }

    static func countUnlessCancelled(_ text: String) -> Self? {
        guard !Task.isCancelled else { return nil }
        let source = nativeSource(text)
        let counts = Self(text: source, isCancelled: { Task.isCancelled })
        return Task.isCancelled ? nil : counts
    }

    static func nativeSource(_ text: String) -> String {
        if text.utf8.withContiguousStorageIfAvailable({ _ in true }) == true { return text }
        return ExactSourceText.nativeCopy(of: text as NSString) ?? text
    }

    private init(text: String, isCancelled: @escaping () -> Bool) {
        if let ascii = text.utf8.withContiguousStorageIfAvailable({ bytes -> plainsong_ascii_stats_t? in
            guard plainsong_is_ascii(bytes.baseAddress, bytes.count) else { return nil }
            return plainsong_ascii_stats(bytes.baseAddress, bytes.count)
        }) ?? nil {
            characterCount = ascii.characters
            wordCount = ascii.words
            lineCount = ascii.lines
            return
        }

        var characters = 0
        var lines = 1
        for character in text {
            characters += 1
            if character.isNewline { lines += 1 }
            if characters.isMultiple(of: 4096), isCancelled() { break }
        }
        characterCount = characters
        lineCount = lines

        var words = 0
        if !isCancelled() {
            text.enumerateSubstrings(
                in: text.startIndex ..< text.endIndex,
                options: [.byWords, .substringNotRequired]
            ) { _, _, _, stop in
                words += 1
                if words.isMultiple(of: 256), isCancelled() { stop = true }
            }
        }
        wordCount = words
    }
}
