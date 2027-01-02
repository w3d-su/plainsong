import Foundation
import MarkdownCore
import SwiftTreeSitter

/// Thin compatibility wrapper delegating directly to `MarkdownSyntaxParser.foldPlan(...)`.
public final class WYSIWYGFoldParser {
    private let parser: MarkdownSyntaxParser

    public init() throws {
        parser = try MarkdownSyntaxParser()
    }

    public init(parser: MarkdownSyntaxParser) {
        self.parser = parser
    }

    public func foldPlan(
        in source: String, fileKind: FileKind, visibleRange requestedRange: NSRange,
        selection: NSRange, tableRegionsEnabled: Bool = false
    ) -> WYSIWYGFoldPlan {
        parser.foldPlan(
            in: source, fileKind: fileKind, visibleRange: requestedRange,
            selection: selection, tableRegionsEnabled: tableRegionsEnabled
        )
    }
}

/// Pure fold and image-region model. Mac presentation maps these ranges onto
/// AppKit attributes; this type has no color, font, or view.
public struct WYSIWYGFoldPlan: Equatable, Sendable {
    public let visibleRange: NSRange, regions: [WYSIWYGFoldRegion]
    public let imageRegions: [MarkdownInlineImageRegion], tableRegions: [WYSIWYGTableRegion]
    public let linkFoldingEnabled: Bool

    public init(
        visibleRange: NSRange, regions: [WYSIWYGFoldRegion],
        imageRegions: [MarkdownInlineImageRegion] = [],
        tableRegions: [WYSIWYGTableRegion] = [], linkFoldingEnabled: Bool = false
    ) {
        self.visibleRange = visibleRange
        self.regions = regions
        self.imageRegions = imageRegions
        self.tableRegions = tableRegions
        self.linkFoldingEnabled = linkFoldingEnabled
    }

    public var foldedRanges: [NSRange] {
        NSRange.merged(regions.filter { !$0.isRevealed }.flatMap(\.foldRanges))
    }
}

public struct WYSIWYGFoldRegion: Equatable, Sendable {
    public enum Kind: Equatable, Hashable, Sendable {
        case heading(level: Int), strong, emphasis, strikethrough, inlineCode, link
    }

    public let kind: Kind, sourceRange: NSRange, contentRange: NSRange, revealRange: NSRange
    public let foldRanges: [NSRange], isRevealed: Bool

    public init(
        kind: Kind, sourceRange: NSRange, contentRange: NSRange,
        revealRange: NSRange, foldRanges: [NSRange], isRevealed: Bool
    ) {
        self.kind = kind
        self.sourceRange = sourceRange
        self.contentRange = contentRange
        self.revealRange = revealRange
        self.foldRanges = foldRanges
        self.isRevealed = isRevealed
    }
}

struct WYSIWYGFoldCandidate: Hashable {
    let kind: WYSIWYGFoldRegion.Kind, sourceRange: NSRange, contentRange: NSRange
    let revealRange: NSRange, foldRanges: [NSRange]
}

extension MarkdownSyntaxParser {
    private static let inlineDelimiterSpecs: [String: (WYSIWYGFoldRegion.Kind, [String])] = [
        "strong_emphasis": (.strong, ["**", "__"]),
        "emphasis": (.emphasis, ["*", "_"]),
        "strikethrough": (.strikethrough, ["~~", "~"]),
    ]

    func buildFoldPlan(
        output: PassOutput, visibleRange: NSRange, selection: NSRange, linkFoldingEnabled: Bool
    ) -> WYSIWYGFoldPlan {
        let sorted = output.candidates.filter { $0.sourceRange.intersects(visibleRange) }.sorted {
            $0.sourceRange.location != $1.sourceRange.location
                ? $0.sourceRange.location < $1.sourceRange.location : $0.sourceRange.length > $1.sourceRange.length
        }
        let regions = sorted.map { cand in
            let revealed = selection.length == 0
                ? (selection.location >= cand.revealRange.location && selection.location < NSMaxRange(cand.revealRange))
                : NSIntersectionRange(selection, cand.revealRange).length > 0
            return WYSIWYGFoldRegion(
                kind: cand.kind, sourceRange: cand.sourceRange, contentRange: cand.contentRange,
                revealRange: cand.revealRange, foldRanges: cand.foldRanges, isRevealed: revealed
            )
        }
        return WYSIWYGFoldPlan(
            visibleRange: visibleRange, regions: regions,
            imageRegions: output.imageRegions.filter { $0.sourceRange.intersects(visibleRange) },
            tableRegions: output.tableRegions.filter { $0.sourceRange.intersects(visibleRange) },
            linkFoldingEnabled: linkFoldingEnabled
        )
    }

    func headingCandidate(from node: Node, storage: NSString, baseLocation: Int) -> WYSIWYGFoldCandidate? {
        let localSource = nsRange(for: node), sourceRange = localSource.offset(by: baseLocation)
        let first = storage.markdownLineBounds(containing: localSource.location)
        let last = storage.markdownLineBounds(containing: max(localSource.location, NSMaxRange(localSource) - 1))
        let revealRange = NSRange(first.start, last.end - first.start).offset(by: baseLocation)
        let contentRange = node.child(byFieldName: "heading_content").map { contentNode -> NSRange in
            var rng = nsRange(for: contentNode)
            while rng.length > 0, NSMaxRange(rng) <= storage.length {
                let unit = storage.character(at: NSMaxRange(rng) - 1)
                guard unit == 10 || unit == 13 else { break }
                rng.length -= 1
            }
            return rng.offset(by: baseLocation)
        } ?? NSRange(NSMaxRange(sourceRange), 0)

        var foldRanges: [NSRange] = []
        node.forEachChild { child in
            guard let type = child.nodeType else { return }
            if type.hasPrefix("atx_h"), type.hasSuffix("_marker") {
                var marker = nsRange(for: child)
                // Consume spaces and tabs separating `#` markers from heading content (BUG-14).
                while NSMaxRange(marker) < storage.length {
                    let unit = storage.character(at: NSMaxRange(marker))
                    guard unit == 32 || unit == 9 else { break }
                    marker.length += 1
                }
                foldRanges.append(marker.offset(by: baseLocation))
            } else if type.hasPrefix("setext_h") { foldRanges.append(nsRange(for: child, offset: baseLocation)) }
        }
        guard !foldRanges.isEmpty else { return nil }
        return WYSIWYGFoldCandidate(
            kind: .heading(level: headingLevel(from: node)), sourceRange: sourceRange,
            contentRange: contentRange, revealRange: revealRange, foldRanges: foldRanges
        )
    }

    func inlineCandidate(from node: Node, inlineNS: NSString, baseLocation: Int) -> WYSIWYGFoldCandidate? {
        guard let type = node.nodeType else { return nil }
        if let (kind, markers) = Self.inlineDelimiterSpecs[type] {
            let local = nsRange(for: node)
            guard NSMaxRange(local) <= inlineNS.length else { return nil }
            let text = inlineNS.substring(with: local)
            guard let marker = markers.first(where: {
                text.hasPrefix($0) && text.hasSuffix($0) && local.length > $0.utf16.count * 2
            }) else { return nil }
            // GFM pairs only `~` runs of the same length, so in `~~a~ b` a `~` next to another one is text.
            if marker == "~", [local.location - 1, local.location + 1, NSMaxRange(local) - 2, NSMaxRange(local)]
                .contains(where: { $0 >= 0 && $0 < inlineNS.length && inlineNS.character(at: $0) == 0x7E })
            { return nil }
            let len = marker.utf16.count
            return delimitedCandidate(
                kind: kind, source: local, open: NSRange(local.location, len),
                close: NSRange(NSMaxRange(local) - len, len), base: baseLocation
            )
        }
        if type == "code_span" { return codeSpanCandidate(from: node, base: baseLocation) }
        return type == "inline_link" ? inlineLinkCandidate(from: node, base: baseLocation) : nil
    }

    func inlineImageRegion(from node: Node, inlineSource: String, baseLocation: Int) -> MarkdownInlineImageRegion? {
        guard node.nodeType == "image", node.firstChild(named: "link_label") == nil,
              let pathNode = node.firstChild(named: "link_destination") else { return nil }
        let src = nsRange(for: node)
        let alt = node.firstChild(named: "image_description").map { nsRange(for: $0) } ?? NSRange(src.location + 2, 0)
        return MarkdownInlineImageRegion(
            in: inlineSource, sourceRange: src, altTextRange: alt,
            sourcePathRange: nsRange(for: pathNode),
            titleRange: node.firstChild(named: "link_title").map { nsRange(for: $0) }
        )?.offset(by: baseLocation)
    }

    private func codeSpanCandidate(from node: Node, base: Int) -> WYSIWYGFoldCandidate? {
        var first: NSRange?, last: NSRange?
        node.forEachChild { child in
            guard child.nodeType == "code_span_delimiter" else { return }
            let delim = nsRange(for: child)
            if first == nil { first = delim }
            last = delim
        }
        guard let open = first, let close = last, open != close else { return nil }
        return delimitedCandidate(kind: .inlineCode, source: nsRange(for: node), open: open, close: close, base: base)
    }

    private func delimitedCandidate(
        kind: WYSIWYGFoldRegion.Kind, source: NSRange, open: NSRange, close: NSRange, base: Int
    ) -> WYSIWYGFoldCandidate {
        let absSource = source.offset(by: base)
        return WYSIWYGFoldCandidate(
            kind: kind, sourceRange: absSource,
            contentRange: NSRange(NSMaxRange(open) + base, max(0, close.location - NSMaxRange(open))),
            revealRange: absSource, foldRanges: [open.offset(by: base), close.offset(by: base)]
        )
    }

    private func inlineLinkCandidate(from node: Node, base: Int) -> WYSIWYGFoldCandidate? {
        guard let linkText = node.firstChild(named: "link_text") else { return nil }
        let source = nsRange(for: node, offset: base), content = nsRange(for: linkText, offset: base)
        let folds = [
            NSRange(source.location, max(0, content.location - source.location)),
            NSRange(NSMaxRange(content), max(0, NSMaxRange(source) - NSMaxRange(content))),
        ].filter { $0.length > 0 }
        guard !folds.isEmpty else { return nil }
        return WYSIWYGFoldCandidate(
            kind: .link, sourceRange: source, contentRange: content, revealRange: source, foldRanges: folds
        )
    }
}
