import AppKit
import os

/// Attribute carried by raw backing ranges that currently have an image projection.
/// Supports pre-construction `Signature` checks so unchanged thumbnails skip PNG decoding.
final class WYSIWYGImagePresentationMarker: NSObject {
    static let attribute = NSAttributedString.Key("app.plainsong.wysiwyg.imagePresentation")

    enum VisualState: Equatable {
        case loading, failed
        case ready(
            resolvedWorkspaceRelativePath: String, modificationDate: Date,
            pixelWidth: Int, pixelHeight: Int, pngByteCount: Int
        )
    }

    struct Signature: Equatable {
        let generation: UInt64, sourceRange: NSRange, altText: String, canvasSize: NSSize, visualState: VisualState
    }

    let generation: UInt64, sourceRange: NSRange, source, altText: String
    let canvasSize: NSSize, contentRect: NSRect, visualState: VisualState, image: NSImage, lineHeightFont: NSFont
    private struct CachedFont: @unchecked Sendable { let font: NSFont }
    private static let lineHeightFontCache = OSAllocatedUnfairLock(initialState: [Int: CachedFont]())

    var signature: Signature {
        .init(
            generation: generation, sourceRange: sourceRange, altText: altText,
            canvasSize: canvasSize, visualState: visualState
        )
    }

    var resolvedWorkspaceRelativePath: String? {
        if case let .ready(path, _, _, _, _) = visualState { return path }
        return nil
    }

    private static func readyState(_ thumb: EditorImageThumbnail) -> VisualState {
        .ready(
            resolvedWorkspaceRelativePath: thumb.resolvedWorkspaceRelativePath,
            modificationDate: thumb.contentModificationDate, pixelWidth: thumb.pixelWidth,
            pixelHeight: thumb.pixelHeight, pngByteCount: thumb.pngData.count
        )
    }

    /// Computes the expected signature without decoding PNG data or allocating an `NSImage`.
    static func expectedSignature(
        generation: UInt64, sourceRange: NSRange, altText: String,
        canvasSize: NSSize, outcome: EditorImageThumbnailOutcome?
    ) -> Signature {
        let state: VisualState = switch outcome {
        case let .ready(thumb): readyState(thumb)
        case .failed: .failed
        case .none: .loading
        case .stayRaw: preconditionFailure("Stay-raw outcomes must never receive a presentation marker")
        }
        return .init(
            generation: generation, sourceRange: sourceRange, altText: altText,
            canvasSize: canvasSize, visualState: state
        )
    }

    init(
        generation: UInt64, sourceRange: NSRange, source: String,
        altText: String, canvasSize: NSSize, outcome: EditorImageThumbnailOutcome?
    ) {
        self.generation = generation
        self.sourceRange = sourceRange
        self.source = source
        self.altText = altText
        self.canvasSize = canvasSize
        var rect = NSRect.zero, state: VisualState = .loading, decodedImg: NSImage?
        switch outcome {
        case let .ready(thumb):
            let proposed = WYSIWYGImagePresentationMetrics.contentRect(
                pixelWidth: thumb.pixelWidth, pixelHeight: thumb.pixelHeight, canvasSize: canvasSize
            )
            if let img = NSImage(data: thumb.pngData), img.isValid, !proposed.isEmpty {
                rect = proposed
                state = Self.readyState(thumb)
                decodedImg = img
            } else { state = .failed }
        case .failed: state = .failed
        case .none: state = .loading
        case .stayRaw: preconditionFailure("Stay-raw outcomes must never receive a presentation marker")
        }
        contentRect = rect
        visualState = state
        let desc = altText.isEmpty ? "Image" : altText
        image = Self.renderImage(canvasSize: canvasSize, decoded: decodedImg, rect: rect, description: desc)
        lineHeightFont = Self.cachedLineHeightFont(for: canvasSize.height)
        super.init()
    }

    private static func renderImage(
        canvasSize: NSSize, decoded: NSImage?, rect: NSRect, description: String
    ) -> NSImage {
        let rendered = NSImage(size: canvasSize, flipped: false) { bounds in
            NSColor.quaternaryLabelColor.withAlphaComponent(0.08).setFill()
            let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 8, yRadius: 8)
            path.fill()
            NSColor.separatorColor.withAlphaComponent(0.55).setStroke()
            path.lineWidth = 1
            path.stroke()
            if let decoded {
                let ctx = NSGraphicsContext.current, prev = ctx?.imageInterpolation
                ctx?.imageInterpolation = .high
                decoded.draw(
                    in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil
                )
                if let prev { ctx?.imageInterpolation = prev }
            } else {
                let label = description as NSString
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: 12, weight: .medium),
                    .foregroundColor: NSColor.secondaryLabelColor,
                ]
                let size = label.size(withAttributes: attrs)
                let chipW = min(max(size.width + 20, 64), max(bounds.width - 12, 1))
                let chipH = min(max(size.height + 10, 24), max(bounds.height - 12, 1))
                let chip = NSRect(
                    x: floor((bounds.width - chipW) / 2), y: floor((bounds.height - chipH) / 2),
                    width: chipW, height: chipH
                )
                NSColor.controlBackgroundColor.setFill()
                NSBezierPath(roundedRect: chip, xRadius: 7, yRadius: 7).fill()
                label.draw(
                    with: chip.insetBy(dx: 10, dy: 5), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                    attributes: attrs
                )
            }
            return true
        }
        rendered.accessibilityDescription = description
        return rendered
    }

    private static func cachedLineHeightFont(for targetHeight: CGFloat) -> NSFont {
        let bucket = max(Int(targetHeight.rounded()), 1)
        if let cached = lineHeightFontCache.withLock({ $0[bucket] }) { return cached.font }
        var size = CGFloat(bucket), font = NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
        for _ in 0 ..< 4 {
            let lineH = font.ascender - font.descender + font.leading
            guard lineH > 0 else { break }
            size *= CGFloat(bucket) / lineH
            font = NSFont.monospacedSystemFont(ofSize: max(size, 1), weight: .regular)
        }
        let entry = CachedFont(font: font)
        lineHeightFontCache.withLock { map in
            if map.count > 128 { map.removeAll() }
            map[bucket] = entry
        }
        return font
    }
}

enum WYSIWYGImagePresentationMetrics {
    static let maximumDisplayWidth: CGFloat = 360, maximumDisplayHeight: CGFloat = 300, interImageSpacing: CGFloat = 8

    static func canvasSize(availableWidth: CGFloat, imageCountInParagraph: Int) -> NSSize {
        let count = max(imageCountInParagraph, 1)
        let bounded = max(availableWidth.isFinite ? availableWidth : maximumDisplayWidth, 1)
        let rawW = (bounded - interImageSpacing * CGFloat(count - 1)) / CGFloat(count)
        let width = floor(min(max(rawW, 1), maximumDisplayWidth))
        let height = floor(min(max(width * 2 / 3, 24), maximumDisplayHeight))
        return NSSize(width: max(width, 1), height: max(height, 1))
    }

    static func contentRect(pixelWidth: Int, pixelHeight: Int, canvasSize: NSSize) -> NSRect {
        guard pixelWidth > 0, pixelHeight > 0 else { return .zero }
        let sx = max(canvasSize.width - 16, 1) / CGFloat(pixelWidth)
        let sy = max(canvasSize.height - 16, 1) / CGFloat(pixelHeight), scale = min(sx, sy)
        let wid = max(floor(CGFloat(pixelWidth) * scale), 1), hgt = max(floor(CGFloat(pixelHeight) * scale), 1)
        let ox = floor((canvasSize.width - wid) / 2), oy = floor((canvasSize.height - hgt) / 2)
        return NSRect(x: ox, y: oy, width: wid, height: hgt)
    }

    /// STTextView paints each line raised by `height × (multiple − 1) / 2`, taking the
    /// multiple from the paragraph's own style or else from the text view's default (1.25 in
    /// the app). Highlighting replaces every attribute, so TextKit lays these paragraphs out
    /// without a multiple while the painter still raises them: 2 pt for a text line, 30 pt
    /// for a 240 pt canvas line, which then covers the lines above it. A projected paragraph
    /// that holds an image gets `lineHeightMultiple = 0` (no multiple, which STTextView reads
    /// as 1), so its lines paint where TextKit placed them.
    static func paintLinesWhereLaidOut(in paragraph: NSMutableAttributedString) {
        guard paragraph.length > 0 else { return }
        let full = NSRange(0, paragraph.length)
        guard let own = paragraph.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle else {
            paragraph.addAttribute(.paragraphStyle, value: NSParagraphStyle.default, range: full)
            return
        }
        guard own.lineHeightMultiple != 0 else { return }
        let style = NSMutableParagraphStyle()
        style.setParagraphStyle(own)
        style.lineHeightMultiple = 0
        paragraph.addAttribute(.paragraphStyle, value: style, range: full)
    }
}

@MainActor
extension MarkdownSTTextView {
    func applyWYSIWYGImagePresentationMarkers(
        _ markers: [WYSIWYGImagePresentationMarker], replacing previousMarkers: [WYSIWYGImagePresentationMarker],
        generation: UInt64, forceReapply: Bool
    ) {
        guard let storage = (textContentManager as? NSTextContentStorage)?.textStorage else { return }
        let attr = WYSIWYGImagePresentationMarker.attribute
        let prevMap = Dictionary(uniqueKeysWithValues: previousMarkers.map { ($0.sourceRange, $0) })
        let nextMap = Dictionary(uniqueKeysWithValues: markers.map { ($0.sourceRange, $0) })
        let changed = Set(prevMap.keys).union(nextMap.keys).filter {
            forceReapply || prevMap[$0]?.signature != nextMap[$0]?.signature
        }
        wysiwygZeroWidthContentStorageDelegate?.imagePresentationGeneration = generation
        guard !changed.isEmpty else { return }
        preservingPresentationState(in: storage) {
            storage.beginEditing()
            for range in changed {
                let target = range.clamped(toLength: storage.length)
                if target.length > 0 { storage.removeAttribute(attr, range: target) }
                if let mk = nextMap[range], mk.sourceRange.length > 0,
                   mk.sourceRange.fits(inUTF16Length: storage.length)
                {
                    storage.addAttribute(attr, value: mk, range: mk.sourceRange)
                }
            }
            storage.endEditing()
        }
        invalidatePresentationParagraphs(containing: Array(changed))
    }

    func setWYSIWYGImagePresentationGeneration(_ generation: UInt64?, invalidating ranges: [NSRange]) {
        guard wysiwygZeroWidthContentStorageDelegate?.imagePresentationGeneration != generation else { return }
        wysiwygZeroWidthContentStorageDelegate?.imagePresentationGeneration = generation
        invalidatePresentationParagraphs(containing: ranges)
    }

    func revealWYSIWYGImagePresentationIfNeeded(at caret: Int) {
        guard let range = wysiwygImageRange(at: caret, interiorOnly: false),
              let storage = (textContentManager as? NSTextContentStorage)?.textStorage else { return }
        preservingPresentationState(in: storage) {
            storage.removeAttribute(WYSIWYGImagePresentationMarker.attribute, range: range)
        }
        if let ctrl = (textDelegate as? MarkdownTextViewCoordinator)?.imageThumbnailPresentationController {
            ctrl.appliedMarkers = ctrl.appliedMarkers.filter { !$0.value.sourceRange.intersects(range) }
        }
        invalidatePresentationParagraphs(containing: [range])
    }

    func wysiwygImageRange(at offset: Int, interiorOnly: Bool) -> NSRange? {
        guard let storage = (textContentManager as? NSTextContentStorage)?.textStorage,
              let gen = wysiwygZeroWidthContentStorageDelegate?.imagePresentationGeneration,
              interiorOnly ? (offset > 0 && offset < storage.length) : (offset >= 0 && offset <= storage.length)
        else { return nil }
        let probes = interiorOnly ? [offset - 1] : [min(offset, max(storage.length - 1, 0)), offset - 1]
        let attr = WYSIWYGImagePresentationMarker.attribute, full = NSRange(0, storage.length)
        for probe in probes where probe >= 0 && probe < storage.length {
            var eff = NSRange(0, 0)
            let mk = storage.attribute(attr, at: probe, longestEffectiveRange: &eff, in: full)
                as? WYSIWYGImagePresentationMarker
            guard mk?.generation == gen else { continue }
            if interiorOnly ? (offset < NSMaxRange(eff)) : (offset >= eff.location && offset <= NSMaxRange(eff)) {
                return eff
            }
        }
        return nil
    }
}
