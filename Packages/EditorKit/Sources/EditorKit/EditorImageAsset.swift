import AppKit
import Foundation
import ImageIO
import MarkdownCore
import os
import UniformTypeIdentifiers

public enum EditorImageAsset: Equatable, Sendable {
    case data(Data, suggestedFilename: String), tiff(Data, fallbackText: String? = nil), file(URL)
}

/// Transactional result of placing editor image assets.
public struct EditorImageAssetInsertion: Sendable {
    public let relativePaths: [String]
    let replacement: String, onDocumentChanged: @MainActor @Sendable () -> Void
    let validateBeforeCommit: @MainActor @Sendable () async -> Bool
    private let terminal = OSAllocatedUnfairLock(initialState: UInt8(0))
    private let commitHandler: @MainActor @Sendable () -> Void
    private let discardHandler: @MainActor @Sendable () async -> Void

    public init(
        relativePaths: [String],
        validateBeforeCommit: @escaping @MainActor @Sendable () async -> Bool = { true },
        onDocumentChanged: @escaping @MainActor @Sendable () -> Void = {},
        commit: @escaping @MainActor @Sendable () -> Void = {},
        discard: @escaping @MainActor @Sendable () async -> Void = {}
    ) {
        self.relativePaths = relativePaths
        replacement = relativePaths.map { SmartPaste.imageInsertion(relativePath: $0) }.joined(separator: "\n")
        self.onDocumentChanged = onDocumentChanged; self.validateBeforeCommit = validateBeforeCommit
        commitHandler = commit; discardHandler = discard
    }

    public init(fallbackText: String, onDocumentChanged: @escaping @MainActor @Sendable () -> Void = {}) {
        relativePaths = []; replacement = fallbackText; self.onDocumentChanged = onDocumentChanged
        validateBeforeCommit = { true }; commitHandler = {}; discardHandler = {}
    }

    @MainActor func commit() {
        if terminal.withLock({ cur in guard cur == 0 else { return false }; cur = 1; return true }) { commitHandler() }
    }

    @MainActor func discard() async {
        let claimed = terminal.withLock { cur in guard cur == 0 else { return false }; cur = 2; return true }
        if claimed { await discardHandler() }
    }
}

public typealias EditorImageAssetInserter = @MainActor @Sendable ([EditorImageAsset]) async -> EditorImageAssetInsertion

// MARK: - Thumbnail Loader Seam, Refresh Proxy & Presentation Controller

public struct EditorImageThumbnail: Sendable, Equatable {
    public let pngData: Data, pixelWidth, pixelHeight: Int
    public let resolvedWorkspaceRelativePath: String, contentModificationDate: Date
    public init(
        pngData: Data, pixelWidth: Int, pixelHeight: Int,
        resolvedWorkspaceRelativePath: String, contentModificationDate: Date
    ) {
        self.pngData = pngData; self.pixelWidth = pixelWidth; self.pixelHeight = pixelHeight
        self.resolvedWorkspaceRelativePath = resolvedWorkspaceRelativePath
        self.contentModificationDate = contentModificationDate
    }
}

public enum EditorImageThumbnailFailure: Error, Sendable, Equatable {
    case missingFile, unreadableFile, decodeFailed, emptyImage
}

public enum EditorImageThumbnailOutcome: Sendable, Equatable {
    case ready(EditorImageThumbnail), stayRaw(MarkdownImageStayRawReason), failed(EditorImageThumbnailFailure)
}

public protocol EditorImageThumbnailLoading: AnyObject, Sendable {
    func loadThumbnail(
        rootURL: URL, documentDirectoryRelativePath: String, source: String, maxPixelSize: Int
    ) async -> EditorImageThumbnailOutcome
}

public struct EditorImageThumbnailConfiguration {
    public static let defaultMaximumPixelSize = 600
    public let loader: any EditorImageThumbnailLoading, rootURL: URL
    public let documentDirectoryRelativePath: String, maximumPixelSize: Int
    public let refreshProxy: EditorImageThumbnailRefreshProxy?

    public init(
        loader: any EditorImageThumbnailLoading, rootURL: URL, documentDirectoryRelativePath: String,
        maximumPixelSize: Int = Self.defaultMaximumPixelSize, refreshProxy: EditorImageThumbnailRefreshProxy? = nil
    ) {
        precondition(maximumPixelSize > 0, "Thumbnail pixel size must be positive")
        self.loader = loader; self.rootURL = rootURL; self.documentDirectoryRelativePath = documentDirectoryRelativePath
        self.maximumPixelSize = maximumPixelSize; self.refreshProxy = refreshProxy
    }
}

@MainActor
public final class EditorImageThumbnailRefreshProxy {
    var handlers: [UUID: (Set<String>) -> Void] = [:]
    public init() {}

    public func invalidateThumbnails(forWorkspaceRelativePaths paths: [String]) {
        let normalized = Set(paths.compactMap(Self.normalizedWorkspaceRelativePath))
        if !normalized.isEmpty { handlers.values.forEach { $0(normalized) } }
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
        let std = (trimmed as NSString).standardizingPath
        return std != "." && std != ".." && !std.hasPrefix("../") ? std : nil
    }
}

/// Main-actor image thumbnail presentation coordinator.
@MainActor
final class WYSIWYGImagePresentationController {
    private typealias Metrics = WYSIWYGImagePresentationMetrics
    private typealias Marker = WYSIWYGImagePresentationMarker
    private struct Context: Equatable {
        let loaderID: ObjectIdentifier, rootPath, dirPath: String, maxPx: Int, docID: EditorDocumentIdentity?
    }

    private struct LoadKey: Hashable { let source: String, maxPx: Int }
    struct RegionKey: Hashable { let location, length: Int, source: String }
    private struct Region {
        let key: RegionKey, sourceRange, paragraphRange: NSRange, source, altText: String, loadKey: LoadKey
    }

    private struct ActivePlan { let regions: [Region], selection: NSRange, availableWidth: CGFloat }
    private struct InFlightRequest { let id: UUID, generation: UInt64, task: Task<Void, Never> }

    static let retainedOutcomeLimit = 64
    var retainedOutcomeCount: Int {
        outcomes.count
    }

    var appliedMarkers: [RegionKey: WYSIWYGImagePresentationMarker] = [:]

    private var configuration: EditorImageThumbnailConfiguration?, context: Context?, generation: UInt64 = 0
    private var activePlan: ActivePlan?, outcomes: [LoadKey: EditorImageThumbnailOutcome] = [:]
    private var inFlight: [LoadKey: InFlightRequest] = [:]
    private weak var textView: MarkdownSTTextView?, refreshProxy: EditorImageThumbnailRefreshProxy?
    private let refreshAttachmentID = UUID()

    func updateConfiguration(
        _ cfg: EditorImageThumbnailConfiguration?, documentIdentity: EditorDocumentIdentity?,
        isPresentationEnabled: Bool, in textView: MarkdownSTTextView
    ) {
        self.textView = textView
        guard isPresentationEnabled, let cfg else { reset(teardown: true, in: textView); return }
        let next = Context(
            loaderID: ObjectIdentifier(cfg.loader), rootPath: cfg.rootURL.standardizedFileURL.path,
            dirPath: cfg.documentDirectoryRelativePath, maxPx: cfg.maximumPixelSize, docID: documentIdentity
        )
        if context != next { generation &+= 1; reset(teardown: false, in: textView); context = next }
        configuration = cfg
        if refreshProxy !== cfg.refreshProxy {
            refreshProxy?.detach(id: refreshAttachmentID); refreshProxy = cfg.refreshProxy
            refreshProxy?.attach(id: refreshAttachmentID) { [weak self] paths in self?.invalidate(paths: paths) }
        }
    }

    func apply(
        foldPlan: WYSIWYGFoldPlan?, source: String, selection: NSRange, forceReapply: Bool,
        in textView: MarkdownSTTextView
    ) {
        guard let cfg = configuration, context != nil, textView.wysiwygZeroWidthContentStorageDelegate != nil,
              let foldPlan
        else {
            if !appliedMarkers.isEmpty {
                let old = Array(appliedMarkers.values), gen = generation; appliedMarkers.removeAll()
                textView.applyWYSIWYGImagePresentationMarkers([], replacing: old, generation: gen, forceReapply: false)
            }
            activePlan = nil; return
        }
        let src = source as NSString, len = src.length; var seen: Set<RegionKey> = []
        let regions: [Region] = foldPlan.imageRegions.compactMap { reg in
            guard reg.sourceRange.length > 0, reg.sourceRange.fits(inUTF16Length: len),
                  NSMaxRange(reg.altTextRange) <= len, NSMaxRange(reg.sourcePathRange) <= len else { return nil }
            let imgSrc = src.substring(with: reg.sourcePathRange), rng = reg.sourceRange
            let key = RegionKey(location: rng.location, length: rng.length, source: imgSrc)
            guard seen.insert(key).inserted else { return nil }
            return Region(
                key: key, sourceRange: rng, paragraphRange: src.paragraphRange(for: rng),
                source: imgSrc, altText: src.substring(with: reg.altTextRange),
                loadKey: LoadKey(source: imgSrc, maxPx: cfg.maximumPixelSize)
            )
        }
        let cw = textView.textContainer.size.width - textView.textContainer.lineFragmentPadding * 2
        let fallbackW = max(textView.bounds.width - (textView.gutterView?.frame.width ?? 0), 1)
        let availW = cw.isFinite && cw > 1 ? cw : fallbackW
        activePlan = ActivePlan(regions: regions, selection: selection.clamped(toLength: len), availableWidth: availW)
        rebuildPresentation(forceReapply: forceReapply, in: textView)
    }

    func documentTextDidChange(in textView: MarkdownSTTextView) {
        guard configuration != nil else { return }
        generation &+= 1; inFlight.values.forEach { $0.task.cancel() }; inFlight.removeAll(); activePlan = nil
        let oldRanges = appliedMarkers.values.map(\.sourceRange); appliedMarkers.removeAll()
        textView.setWYSIWYGImagePresentationGeneration(nil, invalidating: oldRanges)
    }

    func detach(from textView: MarkdownSTTextView) {
        reset(teardown: true, in: textView); self.textView = nil
    }

    private func reset(teardown: Bool, in textView: MarkdownSTTextView) {
        if teardown {
            guard configuration != nil || context != nil || activePlan != nil || refreshProxy != nil
                || !outcomes.isEmpty || !inFlight.isEmpty || !appliedMarkers.isEmpty else { return }
            refreshProxy?.detach(id: refreshAttachmentID); refreshProxy = nil; configuration = nil; context = nil
        }
        inFlight.values.forEach { $0.task.cancel() }; inFlight.removeAll()
        outcomes.removeAll(); activePlan = nil; appliedMarkers.removeAll()
        if let storage = MarkdownTextView.textStorage(of: textView), storage.length > 0 {
            let full = NSRange(0, storage.length)
            textView.preservingPresentationState(in: storage) {
                storage.removeAttribute(WYSIWYGImagePresentationMarker.attribute, range: full)
            }
            textView.invalidatePresentationParagraphs(containing: [full])
        }
        textView.setWYSIWYGImagePresentationGeneration(nil, invalidating: [])
    }

    private func rebuildPresentation(forceReapply: Bool, in textView: MarkdownSTTextView) {
        guard !textView.hasMarkedText(), let plan = activePlan else { return }
        let paraCounts = Dictionary(grouping: plan.regions, by: \.paragraphRange).mapValues(\.count)
        var nextMarkers: [RegionKey: Marker] = [:], needed: Set<LoadKey> = []
        let sel = plan.selection, gen = generation
        for reg in plan.regions {
            let rng = reg.sourceRange
            let touches = sel.length == 0
                ? (sel.location >= rng.location && sel.location <= NSMaxRange(rng)) : sel.intersects(rng)
            if touches { continue }
            let outcome = outcomes[reg.loadKey]
            if case .stayRaw = outcome { continue }
            if outcome == nil { needed.insert(reg.loadKey) }
            let cnt = paraCounts[reg.paragraphRange] ?? 1
            let canvas = Metrics.canvasSize(availableWidth: plan.availableWidth, imageCountInParagraph: cnt)
            let alt = reg.altText, old = appliedMarkers[reg.key]
            let exp = Marker.expectedSignature(
                generation: gen, sourceRange: rng, altText: alt, canvasSize: canvas, outcome: outcome
            )
            nextMarkers[reg.key] = old?.signature == exp ? old : Marker(
                generation: gen, sourceRange: rng, source: reg.source,
                altText: alt, canvasSize: canvas, outcome: outcome
            )
        }
        let prev = Array(appliedMarkers.values), next = Array(nextMarkers.values); appliedMarkers = nextMarkers
        textView.applyWYSIWYGImagePresentationMarkers(
            next,
            replacing: prev,
            generation: gen,
            forceReapply: forceReapply
        )
        schedulePendingLoads(needed, in: textView)
    }

    private func schedulePendingLoads(_ keys: Set<LoadKey>, in textView: MarkdownSTTextView) {
        guard let cfg = configuration else { return }
        let reqGen = generation, loader = cfg.loader, root = cfg.rootURL, dir = cfg.documentDirectoryRelativePath
        for key in keys where inFlight[key] == nil {
            let id = UUID()
            inFlight[key] = InFlightRequest(id: id, generation: reqGen, task: Task { [weak self, weak textView] in
                let outcome = await loader.loadThumbnail(
                    rootURL: root, documentDirectoryRelativePath: dir, source: key.source, maxPixelSize: key.maxPx
                )
                guard let self, let tv = textView, let req = inFlight[key], req.id == id, req.generation == reqGen
                else { return }
                inFlight[key] = nil
                guard generation == reqGen, self.textView === tv, configuration != nil else { return }
                outcomes[key] = outcome
                if outcomes.count > Self.retainedOutcomeLimit {
                    let planned = Set(activePlan?.regions.map(\.loadKey) ?? [])
                    for old in outcomes.keys where !planned.contains(old) {
                        outcomes[old] = nil; if outcomes.count <= Self.retainedOutcomeLimit { break }
                    }
                }
                rebuildPresentation(forceReapply: false, in: tv)
            })
        }
    }

    private func invalidate(paths: Set<String>) {
        guard let textView, let cfg = configuration else { return }
        let matches = { (src: String) -> Bool in
            guard !src.hasPrefix("/") else { return false }
            let joined = (cfg.documentDirectoryRelativePath as NSString).appendingPathComponent(src)
            return EditorImageThumbnailRefreshProxy.normalizedWorkspaceRelativePath(joined).map(paths.contains) ?? false
        }
        var affected = Set(Set(outcomes.keys).union(inFlight.keys).filter { key in
            if case let .ready(thumb)? = outcomes[key],
               paths.contains(thumb.resolvedWorkspaceRelativePath) { return true }
            return matches(key.source)
        })
        if let plan = activePlan { affected.formUnion(plan.regions.filter { matches($0.source) }.map(\.loadKey)) }
        guard !affected.isEmpty else { return }
        affected.forEach { outcomes[$0] = nil; inFlight[$0]?.task.cancel(); inFlight[$0] = nil }
        if activePlan != nil { rebuildPresentation(forceReapply: false, in: textView) }
    }
}

// MARK: - Pasteboard & Drag-Drop Image Asset Extraction

extension MarkdownSTTextView {
    @objc override func paste(_ sender: Any?) {
        if pasteHandler?(self, .general) != true { super.paste(sender) }
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        !Self.imageFileURLs(from: sender.draggingPasteboard).isEmpty
            ? (imageFileDropHandler == nil ? [] : .copy) : super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let urls = Self.imageFileURLs(from: sender.draggingPasteboard)
        if urls.isEmpty { return super.draggingUpdated(sender) }
        guard imageFileDropHandler != nil else { return [] }
        _ = super.draggingUpdated(sender); return .copy
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let urls = Self.imageFileURLs(from: sender.draggingPasteboard)
        guard !urls.isEmpty else { return super.performDragOperation(sender) }
        _ = super.draggingUpdated(sender); return imageFileDropHandler?(self, urls) == true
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
