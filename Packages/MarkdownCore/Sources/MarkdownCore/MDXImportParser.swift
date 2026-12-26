import Foundation

public enum MDXImportParser {
    /// Streams at most the first 200 lines directly over String indices without splitting the full
    /// document, supporting LF/CRLF/CR, multiline imports, namespace aliases, and skipping code fences.
    public static func componentNames(in text: String) -> [String] {
        var names: [String] = [], seen: Set<String> = [], idx = text.startIndex, lines = 0
        var fence: (char: Character, length: Int)?, pending: String?
        while idx < text.endIndex, lines < 200 {
            lines += 1
            let lineEnd = text[idx...].firstIndex { $0 == "\n" || $0 == "\r" || $0 == "\r\n" } ?? text.endIndex
            let line = text[idx ..< lineEnd].trimmingCharacters(in: .whitespaces)
            idx = lineEnd < text.endIndex ? text.index(after: lineEnd) : text.endIndex
            if updateFence(line, fence: &fence) { pending = nil; continue }
            guard let stmt = pending.map({ $0 + " " + line }) ?? startImport(line) else { continue }
            if let from = stmt.range(of: " from ") ?? stmt.range(of: "}from ") {
                let end = stmt[from].hasPrefix("}") ? stmt.index(after: from.lowerBound) : from.lowerBound
                let clause = String(stmt[stmt.index(stmt.startIndex, offsetBy: 7) ..< end])
                for name in importedNames(from: clause) where seen.insert(name).inserted {
                    names.append(name)
                }
                pending = nil
            } else { pending = stmt.contains(";") || line.isEmpty ? nil : stmt }
        }
        return names
    }

    private static func updateFence(_ line: String, fence: inout (char: Character, length: Int)?) -> Bool {
        if let active = fence {
            let run = line.prefix { $0 == active.char }.count
            if run >= active.length, line.dropFirst(run).allSatisfy({ $0 == " " || $0 == "\t" }) { fence = nil }
            return true
        }
        if let first = line.first, first == "`" || first == "~" {
            let run = line.prefix { $0 == first }.count
            if run >= 3, !(first == "`" && line.dropFirst(run).contains("`")) { fence = (first, run); return true }
        }
        return false
    }

    private static func startImport(_ line: String) -> String? {
        if line.hasPrefix("import "), !line.hasPrefix("import type ") { return line }
        if line.hasPrefix("import\t") || line.hasPrefix("import{") {
            return "import " + line.dropFirst(6).trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    private static func importedNames(from clause: String) -> [String] {
        let trim = clause.trimmingCharacters(in: .whitespaces)
        guard !trim.hasPrefix("type ") else { return [] }
        if trim.hasPrefix("{") { return namedComponents(from: trim) }
        if let open = trim.firstIndex(of: "{") {
            var lead = trim[..<open].trimmingCharacters(in: .whitespaces)
            if lead.hasSuffix(",") { lead.removeLast() }
            return defaultComponent(lead) + namedComponents(from: String(trim[open...]))
        }
        if let comma = trim.firstIndex(of: ",") {
            let right = trim[trim.index(after: comma)...].trimmingCharacters(in: .whitespaces)
            return defaultComponent(String(trim[..<comma]))
                + (right.hasPrefix("* as ") ? defaultComponent(right) : namedComponents(from: right))
        }
        return defaultComponent(trim)
    }

    private static func defaultComponent(_ clause: String) -> [String] {
        let trim = clause.trimmingCharacters(in: .whitespaces)
        let name = trim.hasPrefix("* as ") ? trim.dropFirst(5).trimmingCharacters(in: .whitespaces) : trim
        return isComponentName(name) ? [name] : []
    }

    private static func namedComponents(from clause: String) -> [String] {
        guard let open = clause.firstIndex(of: "{"), let close = clause[open...].firstIndex(of: "}") else { return [] }
        return clause[clause.index(after: open) ..< close].split(separator: ",").compactMap { raw in
            var name = raw.trimmingCharacters(in: .whitespaces)
            if name.hasPrefix("type ") { return nil }
            if let alias = name
                .range(of: " as ") { name = name[alias.upperBound...].trimmingCharacters(in: .whitespaces) }
            return isComponentName(name) ? name : nil
        }
    }

    private static func isComponentName(_ name: String) -> Bool {
        let scalars = name.unicodeScalars
        guard let first = scalars.first, CharacterSet.uppercaseLetters.contains(first) else { return false }
        return scalars.dropFirst().allSatisfy {
            (0x41 ... 0x5A).contains($0.value) || (0x61 ... 0x7A).contains($0.value) || (0x30 ... 0x39)
                .contains($0.value)
                || $0 == "_" || $0 == "$" || $0.properties.isIDContinue
        }
    }
}
