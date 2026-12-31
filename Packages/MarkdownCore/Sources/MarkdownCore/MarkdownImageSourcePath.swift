import Foundation

/// The file paths an inline image destination can name, in the order a reader tries them.
/// This is a pure string rule: callers keep their own scheme and containment checks, and run
/// containment on each path returned here.
public enum MarkdownImageSourcePath {
    /// The percent-decoded path comes first, because that is what the preview loads and what
    /// `SmartPaste.imageInsertion` encodes for. The path as written follows, so a document that
    /// names a file literally called `a%20b.png` without encoding it still finds the file.
    ///
    /// A source with a malformed escape, or one that decodes to a NUL, has only its literal path.
    public static func candidates(for source: String) -> [String] {
        guard source.utf8.contains(UInt8(ascii: "%")),
              let decoded = source.removingPercentEncoding,
              !decoded.utf8.contains(0)
        else {
            return [source]
        }
        return [decoded, source]
    }
}
