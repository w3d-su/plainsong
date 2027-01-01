import Foundation

public struct CompletionDocument: Sendable {
    public private(set) var headingAnchors: [String] = []
    public private(set) var componentNames: [String] = []

    public init(text: String, fileKind: FileKind?) {
        self.init(text: text, headings: true, imports: fileKind == .mdx)
    }

    init(text: String, headings: Bool, imports: Bool) {
        var names = Set<String>()
        var slugs = HeadingSlugs(), openImport: String?
        MarkdownFenceScanner.withScanUnits(of: text) { units in
            var scan = MarkdownFenceLineScan(units: units, indentation: .commonMark)
            var lineNumber = scan.frontmatter?.lineCount ?? 0
            while scan.position < units.count, headings || lineNumber < 200 {
                lineNumber += 1
                let lineStart = scan.position == 0 ? units.byteOrderMarkLength : scan.position
                let insideFence = scan.openFence != nil
                scan.consumeLine()
                guard !insideFence, scan.openFence == nil else {
                    openImport = nil
                    continue
                }
                var start = lineStart
                while start < scan.position, units[start] == 32 || units[start] == 9 {
                    start += 1
                }
                guard start < scan.position else { continue }
                let heading = headings && units[start] == 35 && start - lineStart <= 3 &&
                    (lineStart ..< start).allSatisfy { units[$0] == 32 }
                let isBlank = units[start] == 10 || units[start] == 13
                if isBlank || lineNumber > 200 { openImport = nil }
                let candidate = imports && lineNumber <= 200 && (units[start] == 105 || openImport != nil)
                guard heading || candidate else { continue }
                let lower = units.stringIndex(at: start, in: text)
                let upper = units.stringIndex(at: scan.position, in: text)
                let line = text[lower ..< upper]
                if heading, let slug = slugs.next(for: line) {
                    headingAnchors.append("#" + slug)
                    openImport = nil
                } else if candidate {
                    let statement = openImport.flatMap { MDXImportParser.startsImport(line) ? nil : $0 + line }
                        ?? String(line)
                    let found = MDXImportParser.names(in: statement[...])
                    openImport = found == nil ? statement : nil
                    for name in found ?? [] where names.insert(name).inserted {
                        componentNames.append(name)
                    }
                }
            }
        }
    }
}

private struct HeadingSlugs {
    private var suffixes: [[UInt8]: Int] = [:]

    mutating func next(for line: Substring) -> String? {
        let markers = line.prefix(7).prefix { $0 == "#" }
        guard (1 ... 6).contains(markers.count) else { return nil }
        let title = line[markers.endIndex...]
        if let first = title.utf8.first, ![9, 10, 13, 32].contains(first) { return nil }
        let base = slug(for: title)
        let key = Array(base.utf8)
        var slug = base
        if var suffix = suffixes[key] {
            repeat {
                slug = "\(base)-\(suffix)"
                suffix += 1
            } while suffixes[Array(slug.utf8)] != nil
            suffixes[key] = suffix
        }
        suffixes[Array(slug.utf8)] = 1
        return slug
    }

    private func slug(for title: Substring) -> String {
        var slug = ""
        var separator = false
        let lowercase = title.utf8.contains(0)
            ? title.replacingOccurrences(of: "\0", with: "\u{FFFD}", options: .literal).lowercased(with: nil)
            : title.lowercased(with: nil)
        for scalar in lowercase.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                if separator { slug.append("-") }
                slug.unicodeScalars.append(scalar)
                separator = false
            } else if scalar == "-" || scalar == "_" || scalar == "\u{FEFF}" ||
                (scalar.properties.isWhitespace && scalar != "\u{85}")
            {
                separator = !slug.isEmpty
            }
        }
        return slug.isEmpty ? "section" : slug
    }
}
