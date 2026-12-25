import AppKit
import os

/// Attribute carried by raw backing ranges that currently have an image projection.
/// Supports pre-construction `Signature` checks so unchanged thumbnails skip PNG decoding.
final class WYSIWYGImagePresentationMarker: NSObject {
    static let attribute = NSAttributedString.Key("app.plainsong.wysiwyg.imagePresentation")

    enum VisualState: Equatable {
        case loading
        case failed
        case ready(
            resolvedWorkspaceRelativePath: String,
            modificationDate: Date,
            pixelWidth: Int,
            pixelHeight: Int,
            pngByteCount: Int
        )
    }

    struct Signature: Equatable {
        let generation: UInt64
        let sourceRange: NSRange
        let altText: String
        let canvasSize: NSSize
        let visualState: VisualState
    }

    let generation: UInt64
    let sourceRange: NSRange
    let source: String
    let altText: String
    let canvasSize: NSSize
    let contentRect: NSRect
    let visualState: VisualState
    let image: NSImage
    let lineHeightFont: NSFont

    private struct CachedFont: @unchecked Sendable { let font: NSFont }
    private static let lineHeightFontCache = OSAllocatedUnfairLock(initialState: [Int: CachedFont]())

    var signature: Signature {
        Signature(
            generation: generation, sourceRange: sourceRange, altText: altText,
            canvasSize: canvasSize, visualState: visualState
        )
    }

    var resolvedWorkspaceRelativePath: String? {
        guard case let .ready(path, _, _, _, _) = visualState else { return nil }
        return path
    }

    /// Computes the expected signature without decoding PNG data or allocating an `NSImage`.
    static func expectedSignature(
        generation: UInt64,
        sourceRange: NSRange,
        altText: String,
        canvasSize: NSSize,
        outcome: EditorImageThumbnailOutcome?
    ) -> Signature {
        let state: VisualState = switch outcome {
        case let .ready(thumbnail):
            .ready(
                resolvedWorkspaceRelativePath: thumbnail.resolvedWorkspaceRelativePath,
                modificationDate: thumbnail.contentModificationDate,
                pixelWidth: thumbnail.pixelWidth,
                pixelHeight: thumbnail.pixelHeight,
                pngByteCount: thumbnail.pngData.count
            )
        case .failed:
            .failed
        case .none:
            .loading
        case .stayRaw:
            preconditionFailure("Stay-raw outcomes must never receive a presentation marker")
        }
        return Signature(
            generation: generation, sourceRange: sourceRange, altText: altText,
            canvasSize: canvasSize, visualState: state
        )
    }

    init(
        generation: UInt64,
        sourceRange: NSRange,
        source: String,
        altText: String,
        canvasSize: NSSize,
        outcome: EditorImageThumbnailOutcome?
    ) {
        self.generation = generation
        self.sourceRange = sourceRange
        self.source = source
        self.altText = altText
        self.canvasSize = canvasSize

        let accessibilityDescription = altText.isEmpty ? "Image" : altText
        switch outcome {
        case let .ready(thumbnail):
            let proposedRect = WYSIWYGImagePresentationMetrics.contentRect(
                pixelWidth: thumbnail.pixelWidth, pixelHeight: thumbnail.pixelHeight, canvasSize: canvasSize
            )
            if let thumbnailImage = NSImage(data: thumbnail.pngData), thumbnailImage.isValid, !proposedRect.isEmpty {
                contentRect = proposedRect
                visualState = .ready(
                    resolvedWorkspaceRelativePath: thumbnail.resolvedWorkspaceRelativePath,
                    modificationDate: thumbnail.contentModificationDate,
                    pixelWidth: thumbnail.pixelWidth,
                    pixelHeight: thumbnail.pixelHeight,
                    pngByteCount: thumbnail.pngData.count
                )
                image = Self.makeThumbnailImage(
                    thumbnailImage, contentRect: proposedRect,
                    canvasSize: canvasSize, accessibilityDescription: accessibilityDescription
                )
            } else {
                contentRect = .zero
                visualState = .failed
                image = Self.makePlaceholderImage(
                    altText: altText, canvasSize: canvasSize, accessibilityDescription: accessibilityDescription
                )
            }
        case .failed:
            contentRect = .zero
            visualState = .failed
            image = Self.makePlaceholderImage(
                altText: altText, canvasSize: canvasSize, accessibilityDescription: accessibilityDescription
            )
        case .none:
            contentRect = .zero
            visualState = .loading
            image = Self.makePlaceholderImage(
                altText: altText, canvasSize: canvasSize, accessibilityDescription: accessibilityDescription
            )
        case .stayRaw:
            preconditionFailure("Stay-raw outcomes must never receive a presentation marker")
        }

        lineHeightFont = Self.cachedLineHeightFont(for: canvasSize.height)
        super.init()
    }

    func makeAttachment() -> NSTextAttachment {
        let attachment = NSTextAttachment()
        attachment.image = image
        attachment.bounds = NSRect(
            x: 0, y: lineHeightFont.descender, width: canvasSize.width, height: canvasSize.height
        )
        attachment.allowsTextAttachmentView = false
        return attachment
    }

    private static func makeThumbnailImage(
        _ thumbnail: NSImage, contentRect: NSRect, canvasSize: NSSize, accessibilityDescription: String
    ) -> NSImage {
        let image = NSImage(size: canvasSize, flipped: false) { bounds in
            drawCanvas(in: bounds)
            let context = NSGraphicsContext.current
            let previous = context?.imageInterpolation
            context?.imageInterpolation = .high
            thumbnail.draw(
                in: contentRect,
                from: .zero,
                operation: .sourceOver,
                fraction: 1,
                respectFlipped: true,
                hints: nil
            )
            if let previous { context?.imageInterpolation = previous }
            return true
        }
        image.accessibilityDescription = accessibilityDescription
        return image
    }

    private static func makePlaceholderImage(
        altText: String, canvasSize: NSSize, accessibilityDescription: String
    ) -> NSImage {
        let image = NSImage(size: canvasSize, flipped: false) { bounds in
            drawCanvas(in: bounds)
            let label = altText.isEmpty ? "Image" : altText
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 12, weight: .medium),
                .foregroundColor: NSColor.secondaryLabelColor,
            ]
            let measured = (label as NSString).size(withAttributes: attributes)
            let chipHeight = min(max(measured.height + 10, 24), max(bounds.height - 12, 1))
            let chipWidth = min(max(measured.width + 20, 64), max(bounds.width - 12, 1))
            let chipRect = NSRect(
                x: floor((bounds.width - chipWidth) / 2), y: floor((bounds.height - chipHeight) / 2),
                width: chipWidth, height: chipHeight
            )
            NSColor.controlBackgroundColor.setFill()
            NSBezierPath(roundedRect: chipRect, xRadius: 7, yRadius: 7).fill()
            (label as NSString).draw(
                with: chipRect.insetBy(dx: 10, dy: 5),
                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                attributes: attributes
            )
            return true
        }
        image.accessibilityDescription = accessibilityDescription
        return image
    }

    private static func drawCanvas(in bounds: NSRect) {
        NSColor.quaternaryLabelColor.withAlphaComponent(0.08).setFill()
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 8, yRadius: 8)
        path.fill()
        NSColor.separatorColor.withAlphaComponent(0.55).setStroke()
        path.lineWidth = 1
        path.stroke()
    }

    private static func cachedLineHeightFont(for targetHeight: CGFloat) -> NSFont {
        let bucket = max(Int(targetHeight.rounded()), 1)
        if let cached = lineHeightFontCache.withLock({ $0[bucket] }) { return cached.font }
        var pointSize = CGFloat(bucket)
        var font = NSFont.monospacedSystemFont(ofSize: pointSize, weight: .regular)
        for _ in 0 ..< 4 {
            let lineHeight = font.ascender - font.descender + font.leading
            guard lineHeight > 0 else { break }
            pointSize *= CGFloat(bucket) / lineHeight
            font = NSFont.monospacedSystemFont(ofSize: max(pointSize, 1), weight: .regular)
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
    static let maximumDisplayWidth: CGFloat = 360
    static let maximumDisplayHeight: CGFloat = 300
    static let interImageSpacing: CGFloat = 8

    static func canvasSize(availableWidth: CGFloat, imageCountInParagraph: Int) -> NSSize {
        let count = max(imageCountInParagraph, 1)
        let bounded = max(availableWidth.isFinite ? availableWidth : maximumDisplayWidth, 1)
        let spacing = interImageSpacing * CGFloat(max(count - 1, 0))
        let width = floor(min(max((bounded - spacing) / CGFloat(count), 1), maximumDisplayWidth))
        let height = floor(min(max(width * 2 / 3, 24), maximumDisplayHeight))
        return NSSize(width: max(width, 1), height: max(height, 1))
    }

    static func contentRect(pixelWidth: Int, pixelHeight: Int, canvasSize: NSSize) -> NSRect {
        guard pixelWidth > 0, pixelHeight > 0 else { return .zero }
        let availW = max(canvasSize.width - 16, 1)
        let availH = max(canvasSize.height - 16, 1)
        let scale = min(availW / CGFloat(pixelWidth), availH / CGFloat(pixelHeight))
        let size = NSSize(
            width: max(floor(CGFloat(pixelWidth) * scale), 1),
            height: max(floor(CGFloat(pixelHeight) * scale), 1)
        )
        return NSRect(
            x: floor((canvasSize.width - size.width) / 2), y: floor((canvasSize.height - size.height) / 2),
            width: size.width, height: size.height
        )
    }

    static func paintLinesWhereLaidOut(in paragraph: NSMutableAttributedString) {
        guard paragraph.length > 0 else { return }
        let full = NSRange(location: 0, length: paragraph.length)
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

// MARK: - TextView Image Presentation Hooks

@MainActor
extension MarkdownSTTextView {
    func applyWYSIWYGImagePresentationMarkers(
        _ markers: [WYSIWYGImagePresentationMarker],
        replacing previousMarkers: [WYSIWYGImagePresentationMarker],
        generation: UInt64,
        forceReapply: Bool
    ) {
        guard let textStorage = (textContentManager as? NSTextContentStorage)?.textStorage else { return }
        let prevMap = Dictionary(uniqueKeysWithValues: previousMarkers.map { ($0.sourceRange, $0) })
        let nextMap = Dictionary(uniqueKeysWithValues: markers.map { ($0.sourceRange, $0) })
        let changedRanges = Set(prevMap.keys).union(nextMap.keys).filter { key in
            guard !forceReapply, let prev = prevMap[key], let next = nextMap[key] else { return true }
            return prev.signature != next.signature
        }
        wysiwygZeroWidthContentStorageDelegate?.imagePresentationGeneration = generation
        guard !changedRanges.isEmpty else { return }
        performPresentationAttributeMutation(in: textStorage) {
            textStorage.beginEditing()
            for range in changedRanges {
                let target = range.clamped(toLength: textStorage.length)
                if target.length > 0 { textStorage.removeAttribute(
                    WYSIWYGImagePresentationMarker.attribute,
                    range: target
                ) }
            }
            for range in changedRanges {
                guard let marker = nextMap[range] else { continue }
                let target = marker.sourceRange.clamped(toLength: textStorage.length)
                if target == marker.sourceRange, target.length > 0 {
                    textStorage.addAttribute(WYSIWYGImagePresentationMarker.attribute, value: marker, range: target)
                }
            }
            textStorage.endEditing()
        }
        invalidatePresentationParagraphs(containing: Array(changedRanges))
    }

    func removeAllWYSIWYGImagePresentationMarkers() {
        guard let textStorage = (textContentManager as? NSTextContentStorage)?.textStorage,
              textStorage.length > 0
        else {
            return
        }
        let full = NSRange(location: 0, length: textStorage.length)
        performPresentationAttributeMutation(in: textStorage) {
            textStorage.removeAttribute(WYSIWYGImagePresentationMarker.attribute, range: full)
        }
        invalidatePresentationParagraphs(containing: [full])
    }

    func setWYSIWYGImagePresentationGeneration(_ generation: UInt64?, invalidating ranges: [NSRange]) {
        guard wysiwygZeroWidthContentStorageDelegate?.imagePresentationGeneration != generation else { return }
        wysiwygZeroWidthContentStorageDelegate?.imagePresentationGeneration = generation
        invalidatePresentationParagraphs(containing: ranges)
    }

    func wysiwygImagePresentationSnappedCaretOffset(
        _ offset: Int, preferring direction: WYSIWYGCaretSnap.Direction
    ) -> Int? {
        guard let range = wysiwygImagePresentationRange(containingInterior: offset) else { return nil }
        return WYSIWYGCaretSnap.snap(offset: offset, foldedDelimiterRanges: [range], preferring: direction)
    }

    func revealWYSIWYGImagePresentationIfNeeded(at caret: Int) {
        guard let range = wysiwygImagePresentationRange(touchedBy: caret),
              let textStorage = (textContentManager as? NSTextContentStorage)?.textStorage
        else { return }
        performPresentationAttributeMutation(in: textStorage) {
            textStorage.removeAttribute(WYSIWYGImagePresentationMarker.attribute, range: range)
        }
        (textDelegate as? MarkdownTextViewCoordinator)?.imageThumbnailPresentationController
            .markersWereRemoved(in: range)
        invalidatePresentationParagraphs(containing: [range])
    }

    private func wysiwygImagePresentationRange(containingInterior offset: Int) -> NSRange? {
        guard let textStorage = (textContentManager as? NSTextContentStorage)?.textStorage,
              offset > 0, offset < textStorage.length,
              let generation = wysiwygZeroWidthContentStorageDelegate?.imagePresentationGeneration
        else { return nil }
        var eff = NSRange(location: 0, length: 0)
        let marker = textStorage.attribute(
            WYSIWYGImagePresentationMarker.attribute, at: offset - 1,
            longestEffectiveRange: &eff, in: NSRange(location: 0, length: textStorage.length)
        ) as? WYSIWYGImagePresentationMarker
        return marker?.generation == generation && offset < NSMaxRange(eff) ? eff : nil
    }

    private func wysiwygImagePresentationRange(touchedBy offset: Int) -> NSRange? {
        guard let textStorage = (textContentManager as? NSTextContentStorage)?.textStorage,
              let generation = wysiwygZeroWidthContentStorageDelegate?.imagePresentationGeneration,
              offset >= 0, offset <= textStorage.length
        else { return nil }
        for probe in [min(offset, max(textStorage.length - 1, 0)), offset - 1]
            where probe >= 0 && probe < textStorage.length
        {
            var eff = NSRange(location: 0, length: 0)
            let marker = textStorage.attribute(
                WYSIWYGImagePresentationMarker.attribute, at: probe,
                longestEffectiveRange: &eff, in: NSRange(location: 0, length: textStorage.length)
            ) as? WYSIWYGImagePresentationMarker
            if marker?.generation == generation, offset >= eff.location, offset <= NSMaxRange(eff) { return eff }
        }
        return nil
    }
}
