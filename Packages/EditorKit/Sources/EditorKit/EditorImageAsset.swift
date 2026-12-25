import AppKit
import Foundation
import ImageIO
import MarkdownCore
import os
import UniformTypeIdentifiers

public enum EditorImageAsset: Equatable, Sendable {
    case data(Data, suggestedFilename: String)
    case tiff(Data, fallbackText: String? = nil)
    case file(URL)
}

/// Transactional result of placing editor image assets.
public struct EditorImageAssetInsertion: Sendable {
    public let relativePaths: [String]
    let replacement: String
    let onDocumentChanged: @MainActor @Sendable () -> Void
    private let validateBeforeCommitHandler: @MainActor @Sendable () async -> Bool
    private let terminal: EditorImageAssetInsertionTerminal

    public init(
        relativePaths: [String],
        validateBeforeCommit: @escaping @MainActor @Sendable () async -> Bool = { true },
        onDocumentChanged: @escaping @MainActor @Sendable () -> Void = {},
        commit: @escaping @MainActor @Sendable () -> Void = {},
        discard: @escaping @MainActor @Sendable () async -> Void = {}
    ) {
        self.relativePaths = relativePaths
        replacement = relativePaths.map { SmartPaste.imageInsertion(relativePath: $0) }.joined(separator: "\n")
        self.onDocumentChanged = onDocumentChanged
        validateBeforeCommitHandler = validateBeforeCommit
        terminal = EditorImageAssetInsertionTerminal(commit: commit, discard: discard)
    }

    public init(fallbackText: String, onDocumentChanged: @escaping @MainActor @Sendable () -> Void = {}) {
        relativePaths = []
        replacement = fallbackText
        self.onDocumentChanged = onDocumentChanged
        validateBeforeCommitHandler = { true }
        terminal = EditorImageAssetInsertionTerminal(commit: {}, discard: {})
    }

    @MainActor func validateBeforeCommit() async -> Bool {
        await validateBeforeCommitHandler()
    }

    @MainActor func commit() {
        terminal.commit()
    }

    @MainActor func discard() async {
        await terminal.discard()
    }
}

private final class EditorImageAssetInsertionTerminal: Sendable {
    private enum State { case active, committed, discarded }

    private let state = OSAllocatedUnfairLock(initialState: State.active)
    private let commitHandler: @MainActor @Sendable () -> Void
    private let discardHandler: @MainActor @Sendable () async -> Void

    init(
        commit: @escaping @MainActor @Sendable () -> Void,
        discard: @escaping @MainActor @Sendable () async -> Void
    ) {
        commitHandler = commit
        discardHandler = discard
    }

    @MainActor
    func commit() {
        let shouldCommit = state.withLock { current -> Bool in
            guard current == .active else { return false }
            current = .committed
            return true
        }
        if shouldCommit { commitHandler() }
    }

    @MainActor
    func discard() async {
        let shouldDiscard = state.withLock { current -> Bool in
            guard current == .active else { return false }
            current = .discarded
            return true
        }
        if shouldDiscard { await discardHandler() }
    }
}

public typealias EditorImageAssetInserter = @MainActor @Sendable (
    [EditorImageAsset]
) async -> EditorImageAssetInsertion

// MARK: - Thumbnail Loader Seam & Refresh Proxy

public struct EditorImageThumbnail: Sendable, Equatable {
    public let pngData: Data
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let resolvedWorkspaceRelativePath: String
    public let contentModificationDate: Date

    public init(
        pngData: Data,
        pixelWidth: Int,
        pixelHeight: Int,
        resolvedWorkspaceRelativePath: String,
        contentModificationDate: Date
    ) {
        self.pngData = pngData
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.resolvedWorkspaceRelativePath = resolvedWorkspaceRelativePath
        self.contentModificationDate = contentModificationDate
    }
}

public enum EditorImageThumbnailFailure: Error, Sendable, Equatable {
    case missingFile, unreadableFile, decodeFailed, emptyImage
}

public enum EditorImageThumbnailOutcome: Sendable, Equatable {
    case ready(EditorImageThumbnail)
    case stayRaw(MarkdownImageStayRawReason)
    case failed(EditorImageThumbnailFailure)
}

public protocol EditorImageThumbnailLoading: AnyObject, Sendable {
    func loadThumbnail(
        rootURL: URL,
        documentDirectoryRelativePath: String,
        source: String,
        maxPixelSize: Int
    ) async -> EditorImageThumbnailOutcome
}

public struct EditorImageThumbnailConfiguration {
    public static let defaultMaximumPixelSize = 600

    public let loader: any EditorImageThumbnailLoading
    public let rootURL: URL
    public let documentDirectoryRelativePath: String
    public let maximumPixelSize: Int
    public let refreshProxy: EditorImageThumbnailRefreshProxy?

    public init(
        loader: any EditorImageThumbnailLoading,
        rootURL: URL,
        documentDirectoryRelativePath: String,
        maximumPixelSize: Int = Self.defaultMaximumPixelSize,
        refreshProxy: EditorImageThumbnailRefreshProxy? = nil
    ) {
        precondition(maximumPixelSize > 0, "Thumbnail pixel size must be positive")
        self.loader = loader
        self.rootURL = rootURL
        self.documentDirectoryRelativePath = documentDirectoryRelativePath
        self.maximumPixelSize = maximumPixelSize
        self.refreshProxy = refreshProxy
    }
}

@MainActor
public final class EditorImageThumbnailRefreshProxy {
    private var handlers: [UUID: (Set<String>) -> Void] = [:]

    public init() {}

    public func invalidateThumbnails(forWorkspaceRelativePaths paths: [String]) {
        let normalizedPaths = Set(paths.compactMap(Self.normalizedWorkspaceRelativePath))
        guard !normalizedPaths.isEmpty else { return }
        for handler in handlers.values {
            handler(normalizedPaths)
        }
    }

    func attach(id: UUID, handler: @escaping (Set<String>) -> Void) {
        handlers[id] = handler
    }

    func detach(id: UUID) {
        handlers[id] = nil
    }

    static func normalizedWorkspaceRelativePath(_ path: String) -> String? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("/") else { return nil }
        let standardized = (trimmed as NSString).standardizingPath
        guard standardized != ".", standardized != "..", !standardized.hasPrefix("../") else { return nil }
        return standardized
    }
}

// MARK: - Pasteboard & Drag-Drop Image Asset Extraction

extension MarkdownSTTextView {
    private static let pngPasteboardType = NSPasteboard.PasteboardType("public.png")

    @objc override func paste(_ sender: Any?) {
        if pasteHandler?(self, .general) == true { return }
        super.paste(sender)
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if !Self.imageFileURLs(from: sender.draggingPasteboard).isEmpty {
            return imageFileDropHandler == nil ? [] : .copy
        }
        return super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if !Self.imageFileURLs(from: sender.draggingPasteboard).isEmpty {
            guard imageFileDropHandler != nil else { return [] }
            _ = super.draggingUpdated(sender)
            return .copy
        }
        return super.draggingUpdated(sender)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let imageURLs = Self.imageFileURLs(from: sender.draggingPasteboard)
        guard !imageURLs.isEmpty else { return super.performDragOperation(sender) }
        _ = super.draggingUpdated(sender)
        return imageFileDropHandler?(self, imageURLs) == true
    }

    static func imageAssets(from pasteboard: NSPasteboard) -> [EditorImageAsset] {
        let fileURLs = imageFileURLs(from: pasteboard)
        if !fileURLs.isEmpty { return fileURLs.map(EditorImageAsset.file) }
        if let pngData = pasteboard.data(forType: .png) ?? pasteboard.data(forType: pngPasteboardType) {
            return [.data(pngData, suggestedFilename: "image.png")]
        }
        if let tiff = pasteboard.data(forType: .tiff) {
            if let source = CGImageSourceCreateWithData(tiff as CFData, nil),
               CGImageSourceGetType(source) == UTType.tiff.identifier as CFString,
               let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
               let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0,
               let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0
            {
                return [.tiff(tiff, fallbackText: pasteboard.string(forType: .string))]
            }
            if pasteboard.availableType(from: [.string]) != nil { return [] }
        }
        return NSImage(pasteboard: pasteboard)?.tiffRepresentation.map {
            [.tiff($0, fallbackText: pasteboard.string(forType: .string))]
        } ?? []
    }

    static func imageFileURLs(from pasteboard: NSPasteboard) -> [URL] {
        let objects = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) ?? []
        return objects
            .compactMap { ($0 as? URL) ?? ($0 as? NSURL)?.absoluteURL }
            .filter { $0.isFileURL && UTType(filenameExtension: $0.pathExtension)?.conforms(to: .image) == true }
    }
}
