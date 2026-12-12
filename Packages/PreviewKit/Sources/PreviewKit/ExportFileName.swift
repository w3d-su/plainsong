import Foundation
import MarkdownCore

public enum ExportFileName {
    public static func make(for fileURL: URL?, source: String = "", pathExtension: String = "html") -> String {
        let parsed = Frontmatter.parse(source)
        if !parsed.isMalformed,
           case let .string(title)? = parsed.block?.fields.first(where: { $0.key == "title" })?.value
        {
            let name = sanitize(title)
            if !name.isEmpty { return "\(name).\(pathExtension)" }
        }
        let fallback = sanitize(fileURL?.deletingPathExtension().lastPathComponent ?? "")
        return "\(fallback.isEmpty ? "Untitled" : fallback).\(pathExtension)"
    }

    private static func sanitize(_ value: String) -> String {
        var cleaned = ""
        for scalar in value.unicodeScalars {
            let replace = CharacterSet.controlCharacters.contains(scalar) || scalar == "/" || scalar == ":"
            cleaned.unicodeScalars.append(replace ? "-" : scalar)
        }
        let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines).drop(while: { $0 == "." })
        var bounded = ""
        for character in trimmed {
            guard character.utf8.count <= 200 - bounded.utf8.count else { break }
            bounded.append(character)
        }
        return bounded
    }
}
