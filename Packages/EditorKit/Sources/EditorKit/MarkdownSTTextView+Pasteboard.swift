import AppKit
import ImageIO
import STTextView
import UniformTypeIdentifiers

extension MarkdownSTTextView {
    @objc override func paste(_ sender: Any?) {
        guard canPerformDirectEdit, pasteHandler?(self, .general) != true else { return }
        super.paste(sender)
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard canPerformDirectEdit else { return [] }
        guard !Self.imageFileURLs(from: sender.draggingPasteboard).isEmpty else { return super.draggingEntered(sender) }
        return imageFileDropHandler == nil ? [] : .copy
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard canPerformDirectEdit else { return [] }
        if Self.imageFileURLs(from: sender.draggingPasteboard).isEmpty { return super.draggingUpdated(sender) }
        guard imageFileDropHandler != nil else { return [] }
        _ = super.draggingUpdated(sender)
        return .copy
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard canPerformDirectEdit else { return false }
        let urls = Self.imageFileURLs(from: sender.draggingPasteboard)
        guard !urls.isEmpty else { return super.performDragOperation(sender) }
        _ = super.draggingUpdated(sender)
        return imageFileDropHandler?(self, urls) == true
    }

    static func imageAssets(from pasteboard: NSPasteboard) -> [EditorImageAsset] {
        let urls = imageFileURLs(from: pasteboard)
        if !urls.isEmpty { return urls.map(EditorImageAsset.file) }
        if let png = pasteboard.data(forType: .png) ?? pasteboard.data(forType: .init("public.png")) {
            return [.data(png, suggestedFilename: "image.png")]
        }
        if let tiff = pasteboard.data(forType: .tiff) {
            if let src = CGImageSourceCreateWithData(tiff as CFData, nil),
               CGImageSourceGetType(src) == UTType.tiff.identifier as CFString,
               let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
               (props[kCGImagePropertyPixelWidth] as? Int ?? 0) > 0,
               (props[kCGImagePropertyPixelHeight] as? Int ?? 0) > 0
            { return [.tiff(tiff, fallbackText: pasteboard.string(forType: .string))] }
            if pasteboard.availableType(from: [.string]) != nil { return [] }
        }
        let fallback = pasteboard.string(forType: .string)
        return NSImage(pasteboard: pasteboard)?.tiffRepresentation.map { [.tiff($0, fallbackText: fallback)] } ?? []
    }

    static func imageFileURLs(from pasteboard: NSPasteboard) -> [URL] {
        (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) ?? [])
            .compactMap { ($0 as? URL) ?? ($0 as? NSURL)?.absoluteURL }
            .filter { $0.isFileURL && UTType(filenameExtension: $0.pathExtension)?.conforms(to: .image) == true }
    }
}
