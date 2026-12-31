import AppKit
import MarkdownCore

/// Main-actor presentation coordinator. Requests are asynchronous, coalesced by source,
/// and guarded by an exact document-text generation before they may touch TextKit.
@MainActor
final class WYSIWYGImagePresentationController {
    private struct Context: Equatable {
        let loaderIdentity: ObjectIdentifier
        let rootPath: String
        let documentDirectoryRelativePath: String
        let maximumPixelSize: Int
        let documentIdentity: EditorDocumentIdentity?
    }

    private struct LoadKey: Hashable {
        let source: String
        let maximumPixelSize: Int
    }

    private struct RegionKey: Hashable {
        let location: Int
        let length: Int
        let source: String
    }

    private struct ParagraphKey: Hashable {
        let location: Int
        let length: Int
    }

    private struct Region {
        let key: RegionKey
        let sourceRange: NSRange
        let paragraphRange: NSRange
        let source: String
        let altText: String
        let loadKey: LoadKey
    }

    private struct ActivePlan {
        let regions: [Region]
        let selection: NSRange
        let availableWidth: CGFloat
    }

    private struct InFlightRequest {
        let id: UUID
        let generation: UInt64
        let task: Task<Void, Never>
    }

    private var configuration: EditorImageThumbnailConfiguration?
    private var context: Context?
    private var documentSource: String?
    /// UTF-16 length of `documentSource` — used to skip O(n) equality scans on the apply path.
    private var documentSourceUTF16Length: Int = 0
    private var generation: UInt64 = 0
    private var activePlan: ActivePlan?
    private var outcomes: [LoadKey: EditorImageThumbnailOutcome] = [:]
    static let retainedOutcomeLimit = 64
    var retainedOutcomeCount: Int {
        outcomes.count
    }

    private var inFlight: [LoadKey: InFlightRequest] = [:]
    private var appliedMarkers: [RegionKey: WYSIWYGImagePresentationMarker] = [:]
    private weak var textView: MarkdownSTTextView?
    private weak var refreshProxy: EditorImageThumbnailRefreshProxy?
    private let refreshAttachmentID = UUID()

    func updateConfiguration(
        _ configuration: EditorImageThumbnailConfiguration?,
        documentIdentity: EditorDocumentIdentity?,
        isPresentationEnabled: Bool,
        in textView: MarkdownSTTextView
    ) {
        self.textView = textView
        guard isPresentationEnabled, let configuration else {
            if hasPresentationState {
                teardown(in: textView, removeAllMarkers: true)
            }
            return
        }

        let nextContext = Context(
            loaderIdentity: ObjectIdentifier(configuration.loader),
            rootPath: configuration.rootURL.standardizedFileURL.path,
            documentDirectoryRelativePath: configuration.documentDirectoryRelativePath,
            maximumPixelSize: configuration.maximumPixelSize,
            documentIdentity: documentIdentity
        )
        if context != nextContext {
            beginNewContext(nextContext, in: textView)
        }

        self.configuration = configuration
        attachRefreshProxy(configuration.refreshProxy)
    }

    func apply(
        foldPlan: WYSIWYGFoldPlan?,
        source: String,
        selection: NSRange,
        forceReapply: Bool,
        in textView: MarkdownSTTextView
    ) {
        guard configuration != nil,
              context != nil,
              textView.wysiwygZeroWidthContentStorageDelegate != nil,
              let foldPlan
        else {
            clearActivePresentation(in: textView)
            return
        }

        beginSourceIfNeeded(source, in: textView)
        let regions = makeRegions(from: foldPlan.imageRegions, source: source)
        activePlan = ActivePlan(
            regions: regions,
            selection: selection.clamped(toLength: (source as NSString).length),
            availableWidth: availableWidth(in: textView)
        )
        rebuildPresentation(forceReapply: forceReapply, in: textView)
    }

    func documentTextDidChange(in textView: MarkdownSTTextView) {
        guard configuration != nil,
              let source = MarkdownTextView.textStorage(of: textView)?.string
        else {
            return
        }
        // Text-view change notifications are authoritative. Avoid full-document equality scans
        // (ExactUTF16Text was ~35 ms on large-1mb.md and blew the I8 recompute budget).
        if isSameRecordedSource(source) {
            return
        }
        beginNewSource(source, in: textView)
    }

    /// A whole-source restore clears markers even when the source matches our last
    /// sample. Invalidate cached plans and returning loads until a fresh parse applies.
    func presentationWasReset(in textView: MarkdownSTTextView) {
        guard configuration != nil,
              let source = MarkdownTextView.textStorage(of: textView)?.string
        else {
            return
        }
        beginNewSource(source, in: textView)
    }

    /// The text view removed marker attributes in `range` itself (a click or a single
    /// Replace revealing the raw image). Forget them, so the next plan that still covers
    /// the image writes its marker instead of matching one that is no longer stored.
    func markersWereRemoved(in range: NSRange) {
        appliedMarkers = appliedMarkers.filter { _, marker in
            NSIntersectionRange(marker.sourceRange, range).length == 0
        }
    }

    func detach(from textView: MarkdownSTTextView) {
        if hasPresentationState {
            teardown(in: textView, removeAllMarkers: true)
        }
        self.textView = nil
    }

    private var hasPresentationState: Bool {
        configuration != nil
            || context != nil
            || documentSource != nil
            || activePlan != nil
            || refreshProxy != nil
            || !outcomes.isEmpty
            || !inFlight.isEmpty
            || !appliedMarkers.isEmpty
    }

    private func beginNewContext(_ context: Context, in textView: MarkdownSTTextView) {
        generation &+= 1
        cancelAllRequests()
        outcomes.removeAll()
        activePlan = nil
        documentSource = nil
        documentSourceUTF16Length = 0
        appliedMarkers.removeAll()
        textView.removeAllWYSIWYGImagePresentationMarkers()
        textView.setWYSIWYGImagePresentationGeneration(nil, invalidating: [])
        self.context = context
    }

    private func beginSourceIfNeeded(_ source: String, in textView: MarkdownSTTextView) {
        if isSameRecordedSource(source) {
            return
        }
        beginNewSource(source, in: textView)
    }

    /// O(1)/O(k) identity check — length plus endpoint samples. Full UTF-16 equality is too
    /// expensive on the apply hot path for multi-megabyte documents.
    private func isSameRecordedSource(_ source: String) -> Bool {
        guard documentSource != nil else {
            return false
        }
        let sourceLength = source.utf16.count
        guard documentSourceUTF16Length == sourceLength else {
            return false
        }
        guard sourceLength > 0, let documentSource else {
            return true
        }
        let sample = min(64, sourceLength)
        let previous = documentSource as NSString
        let next = source as NSString
        if previous.substring(with: NSRange(location: 0, length: sample))
            != next.substring(with: NSRange(location: 0, length: sample))
        {
            return false
        }
        let suffixStart = sourceLength - sample
        return previous.substring(with: NSRange(location: suffixStart, length: sample))
            == next.substring(with: NSRange(location: suffixStart, length: sample))
    }

    private func beginNewSource(_ source: String, in textView: MarkdownSTTextView) {
        generation &+= 1
        cancelAllRequests()
        activePlan = nil
        documentSource = source
        documentSourceUTF16Length = source.utf16.count
        let oldRanges = appliedMarkers.values.map(\.sourceRange)
        appliedMarkers.removeAll()
        textView.setWYSIWYGImagePresentationGeneration(nil, invalidating: oldRanges)
    }

    private func clearActivePresentation(in textView: MarkdownSTTextView) {
        guard !appliedMarkers.isEmpty else {
            activePlan = nil
            return
        }
        let oldMarkers = Array(appliedMarkers.values)
        appliedMarkers.removeAll()
        activePlan = nil
        textView.applyWYSIWYGImagePresentationMarkers(
            [],
            replacing: oldMarkers,
            generation: generation,
            forceReapply: false
        )
    }

    private func teardown(in textView: MarkdownSTTextView, removeAllMarkers: Bool) {
        cancelAllRequests()
        attachRefreshProxy(nil)
        configuration = nil
        context = nil
        documentSource = nil
        documentSourceUTF16Length = 0
        activePlan = nil
        outcomes.removeAll()
        appliedMarkers.removeAll()
        if removeAllMarkers {
            textView.removeAllWYSIWYGImagePresentationMarkers()
        }
        textView.setWYSIWYGImagePresentationGeneration(nil, invalidating: [])
    }
}

@MainActor
private extension WYSIWYGImagePresentationController {
    private func makeRegions(
        from imageRegions: [MarkdownInlineImageRegion],
        source: String
    ) -> [Region] {
        let storage = source as NSString
        var seen: Set<RegionKey> = []
        return imageRegions.compactMap { region in
            guard region.sourceRange.location != NSNotFound,
                  region.sourceRange.length > 0,
                  NSMaxRange(region.sourceRange) <= storage.length,
                  NSMaxRange(region.altTextRange) <= storage.length,
                  NSMaxRange(region.sourcePathRange) <= storage.length
            else {
                return nil
            }

            let imageSource = storage.substring(with: region.sourcePathRange)
            let key = RegionKey(
                location: region.sourceRange.location,
                length: region.sourceRange.length,
                source: imageSource
            )
            guard seen.insert(key).inserted else {
                return nil
            }

            return Region(
                key: key,
                sourceRange: region.sourceRange,
                paragraphRange: storage.paragraphRange(for: region.sourceRange),
                source: imageSource,
                altText: storage.substring(with: region.altTextRange),
                loadKey: LoadKey(
                    source: imageSource,
                    maximumPixelSize: configuration?.maximumPixelSize
                        ?? EditorImageThumbnailConfiguration.defaultMaximumPixelSize
                )
            )
        }
    }

    func rebuildPresentation(forceReapply: Bool, in textView: MarkdownSTTextView) {
        guard !textView.hasMarkedText() else {
            return
        }
        guard let activePlan else {
            clearActivePresentation(in: textView)
            return
        }

        let paragraphImageCounts = Dictionary(
            grouping: activePlan.regions,
            by: { ParagraphKey(location: $0.paragraphRange.location, length: $0.paragraphRange.length) }
        ).mapValues(\.count)

        var nextMarkers: [RegionKey: WYSIWYGImagePresentationMarker] = [:]
        var keysNeedingLoad: Set<LoadKey> = []
        for region in activePlan.regions where !activePlan.selection.touchesImageRange(region.sourceRange) {
            let outcome = outcomes[region.loadKey]
            if case .stayRaw = outcome {
                continue
            }
            if outcome == nil {
                keysNeedingLoad.insert(region.loadKey)
            }

            let paragraphKey = ParagraphKey(
                location: region.paragraphRange.location,
                length: region.paragraphRange.length
            )
            let canvasSize = WYSIWYGImagePresentationMetrics.canvasSize(
                availableWidth: activePlan.availableWidth,
                imageCountInParagraph: paragraphImageCounts[paragraphKey] ?? 1
            )
            let proposed = WYSIWYGImagePresentationMarker(
                generation: generation,
                sourceRange: region.sourceRange,
                source: region.source,
                altText: region.altText,
                canvasSize: canvasSize,
                outcome: outcome
            )
            if let existing = appliedMarkers[region.key], existing.signature == proposed.signature {
                nextMarkers[region.key] = existing
            } else {
                nextMarkers[region.key] = proposed
            }
        }

        let previousMarkers = Array(appliedMarkers.values)
        appliedMarkers = nextMarkers
        textView.applyWYSIWYGImagePresentationMarkers(
            Array(nextMarkers.values),
            replacing: previousMarkers,
            generation: generation,
            forceReapply: forceReapply
        )

        for key in keysNeedingLoad {
            scheduleLoad(for: key, in: textView)
        }
    }

    private func scheduleLoad(for key: LoadKey, in textView: MarkdownSTTextView) {
        guard inFlight[key] == nil,
              let configuration
        else {
            return
        }

        let id = UUID()
        let requestGeneration = generation
        let loader = configuration.loader
        let rootURL = configuration.rootURL
        let directory = configuration.documentDirectoryRelativePath
        let task = Task { [weak self, weak textView] in
            let outcome = await loader.loadThumbnail(
                rootURL: rootURL,
                documentDirectoryRelativePath: directory,
                source: key.source,
                maxPixelSize: key.maximumPixelSize
            )
            guard let self, let textView else {
                return
            }
            completeLoad(
                outcome,
                for: key,
                id: id,
                requestGeneration: requestGeneration,
                in: textView
            )
        }
        inFlight[key] = InFlightRequest(id: id, generation: requestGeneration, task: task)
    }

    private func completeLoad(
        _ outcome: EditorImageThumbnailOutcome,
        for key: LoadKey,
        id: UUID,
        requestGeneration: UInt64,
        in textView: MarkdownSTTextView
    ) {
        guard let request = inFlight[key],
              request.id == id,
              request.generation == requestGeneration
        else {
            return
        }
        inFlight[key] = nil
        guard generation == requestGeneration,
              self.textView === textView,
              configuration != nil
        else {
            return
        }

        outcomes[key] = outcome
        trimOutcomes()
        rebuildPresentation(forceReapply: false, in: textView)
    }

    /// Outcomes hold the thumbnail PNG. Sources the plan no longer shows (a deleted image, each
    /// partial path typed on the way to a full one) are dropped once enough have piled up;
    /// a few stay so scrolling back does not load again.
    private func trimOutcomes() {
        guard outcomes.count > Self.retainedOutcomeLimit else {
            return
        }
        let planned = Set(activePlan?.regions.map(\.loadKey) ?? [])
        for key in outcomes.keys where !planned.contains(key) {
            outcomes[key] = nil
            if outcomes.count <= Self.retainedOutcomeLimit {
                break
            }
        }
    }

    func cancelAllRequests() {
        for request in inFlight.values {
            request.task.cancel()
        }
        inFlight.removeAll()
    }

    func attachRefreshProxy(_ proxy: EditorImageThumbnailRefreshProxy?) {
        guard refreshProxy !== proxy else {
            return
        }
        refreshProxy?.detach(id: refreshAttachmentID)
        refreshProxy = proxy
        proxy?.attach(id: refreshAttachmentID) { [weak self] paths in
            self?.invalidate(paths: paths)
        }
    }

    func invalidate(paths: Set<String>) {
        guard let textView else {
            return
        }

        let knownKeys = Set(outcomes.keys).union(inFlight.keys)
        var affectedKeys = Set(knownKeys.compactMap { key -> LoadKey? in
            if let outcome = outcomes[key],
               case let .ready(thumbnail) = outcome,
               paths.contains(thumbnail.resolvedWorkspaceRelativePath)
            {
                return key
            }
            return paths.isDisjoint(with: expectedWorkspaceRelativePaths(for: key.source)) ? nil : key
        })
        if let activePlan {
            affectedKeys.formUnion(activePlan.regions.compactMap { region in
                paths.isDisjoint(with: expectedWorkspaceRelativePaths(for: region.source)) ? nil : region.loadKey
            })
        }
        guard !affectedKeys.isEmpty else {
            return
        }

        for key in affectedKeys {
            outcomes[key] = nil
            inFlight[key]?.task.cancel()
            inFlight[key] = nil
        }
        if activePlan != nil {
            rebuildPresentation(forceReapply: false, in: textView)
        }
    }

    /// Every file the loader may read for `source`. Runs on a workspace change, not while typing.
    func expectedWorkspaceRelativePaths(for source: String) -> [String] {
        guard let configuration else {
            return []
        }
        let directory = configuration.documentDirectoryRelativePath as NSString
        return MarkdownImageSourcePath.candidates(for: source)
            .filter { !$0.hasPrefix("/") }
            .compactMap { path in
                EditorImageThumbnailRefreshProxy.normalizedWorkspaceRelativePath(
                    directory.appendingPathComponent(path)
                )
            }
    }

    func availableWidth(in textView: MarkdownSTTextView) -> CGFloat {
        let containerWidth = textView.textContainer.size.width
            - textView.textContainer.lineFragmentPadding * 2
        if containerWidth.isFinite, containerWidth > 1 {
            return containerWidth
        }
        return max(textView.bounds.width - (textView.gutterView?.frame.width ?? 0), 1)
    }
}

private extension NSRange {
    func touchesImageRange(_ imageRange: NSRange) -> Bool {
        if length == 0 {
            return location >= imageRange.location && location <= NSMaxRange(imageRange)
        }
        return NSIntersectionRange(self, imageRange).length > 0
    }
}
