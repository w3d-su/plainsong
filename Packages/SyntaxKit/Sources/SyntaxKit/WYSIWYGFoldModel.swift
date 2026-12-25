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
        in source: String,
        fileKind: FileKind,
        visibleRange requestedRange: NSRange,
        selection: NSRange,
        tableRegionsEnabled: Bool = false
    ) -> WYSIWYGFoldPlan {
        parser.foldPlan(
            in: source, fileKind: fileKind, visibleRange: requestedRange,
            selection: selection, tableRegionsEnabled: tableRegionsEnabled
        )
    }
}

public struct WYSIWYGFoldPlan: Equatable, Sendable {
    public let visibleRange: NSRange
    public let regions: [WYSIWYGFoldRegion]
    public let imageRegions: [MarkdownInlineImageRegion]
    public let tableRegions: [WYSIWYGTableRegion]
    public let linkFoldingEnabled: Bool

    public init(
        visibleRange: NSRange,
        regions: [WYSIWYGFoldRegion],
        imageRegions: [MarkdownInlineImageRegion] = [],
        tableRegions: [WYSIWYGTableRegion] = [],
        linkFoldingEnabled: Bool = false
    ) {
        self.visibleRange = visibleRange
        self.regions = regions
        self.imageRegions = imageRegions
        self.tableRegions = tableRegions
        self.linkFoldingEnabled = linkFoldingEnabled
    }

    public var foldedRanges: [NSRange] {
        let sorted = regions.filter { !$0.isRevealed }.flatMap(\.foldRanges)
            .filter { $0.location != NSNotFound && $0.length > 0 }
            .sorted { $0.location != $1.location ? $0.location < $1.location : $0.length < $1.length }
        var merged: [NSRange] = []
        for range in sorted {
            if let last = merged.last, range.location <= NSMaxRange(last) {
                merged[merged.count - 1] = NSRange(
                    location: last.location,
                    length: max(NSMaxRange(last), NSMaxRange(range)) - last.location
                )
            } else {
                merged.append(range)
            }
        }
        return merged
    }

    public var revealedRegions: [WYSIWYGFoldRegion] {
        regions.filter(\.isRevealed)
    }
}

public struct WYSIWYGFoldRegion: Equatable, Sendable {
    public enum Kind: Equatable, Hashable, Sendable {
        case heading(level: Int)
        case strong, emphasis, strikethrough, inlineCode, link
    }

    public let kind: Kind
    public let sourceRange: NSRange
    public let contentRange: NSRange
    public let revealRange: NSRange
    public let foldRanges: [NSRange]
    public let isRevealed: Bool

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
    let kind: WYSIWYGFoldRegion.Kind
    let sourceRange: NSRange
    let contentRange: NSRange
    let revealRange: NSRange
    let foldRanges: [NSRange]
}

extension MarkdownSyntaxParser {
    func buildFoldPlan(
        output: AnalysisOutput,
        visibleRange: NSRange,
        selection: NSRange,
        linkFoldingEnabled: Bool
    ) -> WYSIWYGFoldPlan {
        let sorted = output.candidates
            .filter { $0.sourceRange.intersects(visibleRange) }
            .sorted { $0.sourceRange.location != $1.sourceRange.location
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
            visibleRange: visibleRange, regions: regions, imageRegions: output.imageRegions,
            tableRegions: output.tableRegions, linkFoldingEnabled: linkFoldingEnabled
        )
    }

    func headingCandidate(from node: Node, storage: NSString, baseLocation: Int) -> WYSIWYGFoldCandidate? {
        let localSource = nsRange(for: node)
        let sourceRange = localSource.offset(by: baseLocation)
        let firstLine = storage.markdownLineRange(containing: localSource.location)
        let lastLine = storage.markdownLineRange(containing: max(localSource.location, NSMaxRange(localSource) - 1))
        let revealRange = NSRange(location: firstLine.location, length: NSMaxRange(lastLine) - firstLine.location)
            .offset(by: baseLocation)

        let contentRange: NSRange = if let contentNode = node.child(byFieldName: "heading_content") {
            trimTrailingNewlines(nsRange(for: contentNode), in: storage).offset(by: baseLocation)
        } else {
            NSRange(location: NSMaxRange(sourceRange), length: 0)
        }

        var foldRanges: [NSRange] = []
        for idx in 0 ..< node.childCount {
            guard let child = node.child(at: idx), let nodeType = child.nodeType else { continue }
            if nodeType.hasPrefix("atx_h"), nodeType.hasSuffix("_marker") {
                var marker = nsRange(for: child)
                // Consume spaces and tabs separating `#` markers from heading content (BUG-14).
                while NSMaxRange(marker) < storage.length {
                    let unit = storage.character(at: NSMaxRange(marker))
                    guard unit == 32 || unit == 9 else { break }
                    marker.length += 1
                }
                foldRanges.append(marker.offset(by: baseLocation))
            } else if nodeType.hasPrefix("setext_h") {
                foldRanges.append(nsRange(for: child, offset: baseLocation))
            }
        }
        guard !foldRanges.isEmpty else { return nil }
        return WYSIWYGFoldCandidate(
            kind: .heading(level: headingLevel(from: node)), sourceRange: sourceRange,
            contentRange: contentRange, revealRange: revealRange, foldRanges: foldRanges
        )
    }

    func inlineCandidate(from node: Node, inlineNS: NSString, baseLocation: Int) -> WYSIWYGFoldCandidate? {
        switch node.nodeType {
        case "strong_emphasis":
            delimiterCandidate(
                kind: .strong,
                markers: ["**", "__"],
                from: node,
                inlineNS: inlineNS,
                baseLocation: baseLocation
            )
        case "emphasis":
            delimiterCandidate(
                kind: .emphasis,
                markers: ["*", "_"],
                from: node,
                inlineNS: inlineNS,
                baseLocation: baseLocation
            )
        case "strikethrough":
            node.parent?.nodeType == "strikethrough"
                ? nil
                : delimiterCandidate(
                    kind: .strikethrough,
                    markers: ["~~", "~"],
                    from: node,
                    inlineNS: inlineNS,
                    baseLocation: baseLocation
                )
        case "code_span":
            codeSpanCandidate(from: node, baseLocation: baseLocation)
        case "inline_link":
            inlineLinkCandidate(from: node, baseLocation: baseLocation)
        default: nil
        }
    }

    func inlineImageRegion(from node: Node, inlineSource: String, baseLocation: Int) -> MarkdownInlineImageRegion? {
        guard node.nodeType == "image", firstChild(named: "link_label", in: node) == nil,
              let pathNode = firstChild(named: "link_destination", in: node)
        else { return nil }
        let sourceRange = nsRange(for: node)
        let altRange = firstChild(named: "image_description", in: node).map { nsRange(for: $0) }
            ?? NSRange(location: sourceRange.location + 2, length: 0)
        let titleRange = firstChild(named: "link_title", in: node).map { nsRange(for: $0) }
        return MarkdownInlineImageRegion(
            in: inlineSource, sourceRange: sourceRange, altTextRange: altRange,
            sourcePathRange: nsRange(for: pathNode), titleRange: titleRange
        )?.offset(by: baseLocation)
    }

    private func delimiterCandidate(
        kind: WYSIWYGFoldRegion.Kind, markers: [String], from node: Node, inlineNS: NSString, baseLocation: Int
    ) -> WYSIWYGFoldCandidate? {
        let local = nsRange(for: node)
        guard NSMaxRange(local) <= inlineNS.length else { return nil }
        let text = inlineNS.substring(with: local)
        guard let marker = markers.first(where: { delim in
            text.hasPrefix(delim) && text.hasSuffix(delim) && local.length > delim.utf16.count * 2
        }) else { return nil }
        let mLen = marker.utf16.count
        let open = NSRange(location: local.location, length: mLen)
        let close = NSRange(location: NSMaxRange(local) - mLen, length: mLen)
        let absSource = local.offset(by: baseLocation)
        return WYSIWYGFoldCandidate(
            kind: kind, sourceRange: absSource,
            contentRange: NSRange(
                location: NSMaxRange(open) + baseLocation,
                length: max(0, close.location - NSMaxRange(open))
            ),
            revealRange: absSource,
            foldRanges: [open.offset(by: baseLocation), close.offset(by: baseLocation)]
        )
    }

    private func codeSpanCandidate(from node: Node, baseLocation: Int) -> WYSIWYGFoldCandidate? {
        var first: NSRange?; var last: NSRange?
        for idx in 0 ..< node.childCount {
            if let child = node.child(at: idx), child.nodeType == "code_span_delimiter" {
                let delimRange = nsRange(for: child)
                if first == nil { first = delimRange }
                last = delimRange
            }
        }
        guard let open = first, let close = last, open != close else { return nil }
        let absSource = nsRange(for: node, offset: baseLocation)
        return WYSIWYGFoldCandidate(
            kind: .inlineCode, sourceRange: absSource,
            contentRange: NSRange(
                location: NSMaxRange(open) + baseLocation,
                length: max(0, close.location - NSMaxRange(open))
            ),
            revealRange: absSource,
            foldRanges: [open.offset(by: baseLocation), close.offset(by: baseLocation)]
        )
    }

    private func inlineLinkCandidate(from node: Node, baseLocation: Int) -> WYSIWYGFoldCandidate? {
        guard let linkText = firstChild(named: "link_text", in: node) else { return nil }
        let source = nsRange(for: node, offset: baseLocation)
        let content = nsRange(for: linkText, offset: baseLocation)
        var folds: [NSRange] = []
        if content.location > source.location {
            folds.append(NSRange(location: source.location, length: content.location - source.location))
        }
        if NSMaxRange(content) < NSMaxRange(source) {
            folds.append(NSRange(location: NSMaxRange(content), length: NSMaxRange(source) - NSMaxRange(content)))
        }
        guard !folds.isEmpty else { return nil }
        return WYSIWYGFoldCandidate(
            kind: .link,
            sourceRange: source,
            contentRange: content,
            revealRange: source,
            foldRanges: folds
        )
    }

    private func trimTrailingNewlines(_ range: NSRange, in storage: NSString) -> NSRange {
        var trimmed = range
        while trimmed.length > 0, NSMaxRange(trimmed) <= storage.length {
            let unit = storage.character(at: NSMaxRange(trimmed) - 1)
            guard unit == 10 || unit == 13 else { break }
            trimmed.length -= 1
        }
        return trimmed
    }

    private func firstChild(named type: String, in node: Node) -> Node? {
        for idx in 0 ..< node.childCount {
            if let child = node.child(at: idx), child.nodeType == type { return child }
        }
        return nil
    }
}
