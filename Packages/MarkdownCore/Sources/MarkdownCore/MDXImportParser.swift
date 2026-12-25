import Foundation

public enum MDXImportParser {
    private static let maximumScannedLines = 200

    /// Streams at most the first 200 lines directly over UTF-8/String indices without splitting the
    /// full document, supporting LF/CRLF/CR, multiline imports, namespace aliases, and skipping code fences.
    public static func componentNames(in text: String) -> [String] {
        var names: [String] = []
        var seen: Set<String> = []
        var index = text.startIndex
        var lineCount = 0
        var fence: (char: Character, length: Int)?
        var pendingImport: String?

        while index < text.endIndex, lineCount < maximumScannedLines {
            lineCount += 1
            let lineEnd = nextLineBreak(in: text, from: index)
            let line = text[index ..< lineEnd].trimmingCharacters(in: .whitespaces)
            index = advancePastLineBreak(in: text, at: lineEnd)
            if updateFenceState(line, fence: &fence) {
                pendingImport = nil
                continue
            }
            guard let statement = importStatement(for: line, pending: pendingImport) else { continue }
            if let clause = completedImportClause(in: statement) {
                for name in importedComponentNames(from: clause) where seen.insert(name).inserted {
                    names.append(name)
                }
                pendingImport = nil
            } else {
                pendingImport = (statement.contains(";") || line.isEmpty) ? nil : statement
            }
        }
        return names
    }
}

private extension MDXImportParser {
    static func updateFenceState(_ line: String, fence: inout (char: Character, length: Int)?) -> Bool {
        if let active = fence {
            let run = line.prefix { $0 == active.char }.count
            if run >= active.length, line.dropFirst(run).allSatisfy({ $0 == " " || $0 == "\t" }) { fence = nil }
            return true
        }
        if let first = line.first, first == "`" || first == "~" {
            let run = line.prefix { $0 == first }.count
            if run >= 3, !(first == "`" && line.dropFirst(run).contains("`")) {
                fence = (first, run)
                return true
            }
        }
        return false
    }

    static func importStatement(for line: String, pending: String?) -> String? {
        if let pending { return pending + " " + line }
        if line.hasPrefix("import "), !line.hasPrefix("import type ") { return line }
        if line.hasPrefix("import\t") || line.hasPrefix("import{") {
            return "import " + line.dropFirst("import".count).trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    static func completedImportClause(in statement: String) -> String? {
        guard let fromRange = statement.range(of: " from ") ?? statement.range(of: "}from ") else { return nil }
        let start = statement.index(statement.startIndex, offsetBy: "import ".count)
        let end = statement[fromRange].hasPrefix("}") ? statement.index(after: fromRange.lowerBound) : fromRange
            .lowerBound
        return String(statement[start ..< end])
    }

    static func nextLineBreak(in text: String, from start: String.Index) -> String.Index {
        var idx = start
        while idx < text.endIndex {
            let ch = text[idx]
            if ch == "\n" || ch == "\r" || ch == "\r\n" { return idx }
            idx = text.index(after: idx)
        }
        return idx
    }

    static func advancePastLineBreak(in text: String, at index: String.Index) -> String.Index {
        guard index < text.endIndex else { return index }
        return text.index(after: index)
    }

    static func importedComponentNames(from clause: String) -> [String] {
        let trimmed = clause.trimmingCharacters(in: .whitespaces)
        guard !trimmed.hasPrefix("type ") else { return [] }
        if trimmed.hasPrefix("{") { return namedComponentNames(from: trimmed) }
        if let openBrace = trimmed.firstIndex(of: "{") {
            var lead = trimmed[..<openBrace].trimmingCharacters(in: .whitespaces)
            if lead.hasSuffix(",") { lead.removeLast() }
            return defaultComponentName(from: lead) + namedComponentNames(from: String(trimmed[openBrace...]))
        }
        if let comma = trimmed.firstIndex(of: ",") {
            let left = String(trimmed[..<comma])
            let right = String(trimmed[trimmed.index(after: comma)...]).trimmingCharacters(in: .whitespaces)
            return defaultComponentName(from: left)
                + (right.hasPrefix("* as ") ? defaultComponentName(from: right) : namedComponentNames(from: right))
        }
        return defaultComponentName(from: trimmed)
    }

    static func defaultComponentName(from clause: String) -> [String] {
        let trimmed = clause.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return [] }
        let name = trimmed.hasPrefix("* as ")
            ? trimmed.dropFirst("* as ".count).trimmingCharacters(in: .whitespaces)
            : trimmed
        return isComponentName(name) ? [name] : []
    }

    static func namedComponentNames(from clause: String) -> [String] {
        guard let openBrace = clause.firstIndex(of: "{"),
              let closeBrace = clause[openBrace...].firstIndex(of: "}")
        else { return [] }
        return clause[clause.index(after: openBrace) ..< closeBrace].split(separator: ",").compactMap { raw in
            var name = raw.trimmingCharacters(in: .whitespaces)
            if name.hasPrefix("type ") { return nil }
            if let alias = name.range(of: " as ") {
                name = name[alias.upperBound...].trimmingCharacters(in: .whitespaces)
            }
            return isComponentName(name) ? name : nil
        }
    }

    static func isComponentName(_ name: String) -> Bool {
        let scalars = name.unicodeScalars
        guard let first = scalars.first, CharacterSet.uppercaseLetters.contains(first) else { return false }
        return scalars.dropFirst().allSatisfy { scalar in
            (scalar.value >= 0x41 && scalar.value <= 0x5A) || (scalar.value >= 0x61 && scalar.value <= 0x7A)
                || (scalar.value >= 0x30 && scalar.value <= 0x39) || scalar == "_" || scalar == "$"
                || scalar.properties.isIDContinue
        }
    }
}
