import AppKit
import MarkdownCore

/// Main-actor image thumbnail presentation coordinator.
/// Authoritative edits bump `generation` directly (no fragile endpoint sampling), and unchanged
/// images compare lightweight `Signature`s before decoding PNGs or allocating markers.
@MainActor
final class WYSIWYGImagePresentationController {
    private struct Context: Equatable {
        let loaderIdentity: ObjectIdentifier
        let rootPath: String
        let documentDirectoryRelativePath: String
        let maximumPixelSize: Int
        let documentIdentity: EditorDocumentIdentity?
    }

    fileprivate struct LoadKey: Hashable {
        let source: String
        let maximumPixelSize: Int
    }

    fileprivate struct RegionKey: Hashable {
        let location: Int
        let length: Int
        let source: String
    }

    fileprivate struct Region {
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

    static let retainedOutcomeLimit = 64
    var retainedOutcomeCount: Int {
        outcomes.count
    }

    private var configuration: EditorImageThumbnailConfiguration?
    private var context: Context?
    private var generation: UInt64 = 0
    private var activePlan: ActivePlan?
    private var outcomes: [LoadKey: EditorImageThumbnailOutcome] = [:]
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
            if hasPresentationState { teardown(in: textView, removeAllMarkers: true) }
            return
        }
        let nextContext = Context(
            loaderIdentity: ObjectIdentifier(configuration.loader),
            rootPath: configuration.rootURL.standardizedFileURL.path,
            documentDirectoryRelativePath: configuration.documentDirectoryRelativePath,
            maximumPixelSize: configuration.maximumPixelSize,
            documentIdentity: documentIdentity
        )
        if context != nextContext { beginNewContext(nextContext, in: textView) }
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
        guard configuration != nil, context != nil,
              textView.wysiwygZeroWidthContentStorageDelegate != nil,
              let foldPlan
        else {
            clearActivePresentation(in: textView)
            return
        }
        let regions = makeRegions(from: foldPlan.imageRegions, source: source)
        activePlan = ActivePlan(
            regions: regions,
            selection: selection.clamped(toLength: (source as NSString).length),
            availableWidth: availableWidth(in: textView)
        )
        rebuildPresentation(forceReapply: forceReapply, in: textView)
    }

    func documentTextDidChange(in textView: MarkdownSTTextView) {
        guard configuration != nil else { return }
        invalidateSourceGeneration(in: textView)
    }

    func presentationWasReset(in textView: MarkdownSTTextView) {
        guard configuration != nil else { return }
        invalidateSourceGeneration(in: textView)
    }

    func markersWereRemoved(in range: NSRange) {
        appliedMarkers = appliedMarkers.filter { _, marker in
            NSIntersectionRange(marker.sourceRange, range).length == 0
        }
    }

    func detach(from textView: MarkdownSTTextView) {
        if hasPresentationState { teardown(in: textView, removeAllMarkers: true) }
        self.textView = nil
    }

    private var hasPresentationState: Bool {
        configuration != nil || context != nil || activePlan != nil
            || refreshProxy != nil || !outcomes.isEmpty || !inFlight.isEmpty || !appliedMarkers.isEmpty
    }

    private func beginNewContext(_ next: Context, in textView: MarkdownSTTextView) {
        generation &+= 1
        cancelAllRequests()
        outcomes.removeAll()
        activePlan = nil
        appliedMarkers.removeAll()
        textView.removeAllWYSIWYGImagePresentationMarkers()
        textView.setWYSIWYGImagePresentationGeneration(nil, invalidating: [])
        context = next
    }

    private func invalidateSourceGeneration(in textView: MarkdownSTTextView) {
        generation &+= 1
        cancelAllRequests()
        activePlan = nil
        let oldRanges = appliedMarkers.values.map(\.sourceRange)
        appliedMarkers.removeAll()
        textView.setWYSIWYGImagePresentationGeneration(nil, invalidating: oldRanges)
    }

    private func clearActivePresentation(in textView: MarkdownSTTextView) {
        guard !appliedMarkers.isEmpty else { activePlan = nil; return }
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
        activePlan = nil
        outcomes.removeAll()
        appliedMarkers.removeAll()
        if removeAllMarkers { textView.removeAllWYSIWYGImagePresentationMarkers() }
        textView.setWYSIWYGImagePresentationGeneration(nil, invalidating: [])
    }
}

private extension WYSIWYGImagePresentationController {
    func makeRegions(from imageRegions: [MarkdownInlineImageRegion], source: String) -> [Region] {
        let storage = source as NSString
        var seen: Set<RegionKey> = []
        let maxPixels = configuration?.maximumPixelSize ?? EditorImageThumbnailConfiguration.defaultMaximumPixelSize
        return imageRegions.compactMap { region in
            guard region.sourceRange.location != NSNotFound, region.sourceRange.length > 0,
                  NSMaxRange(region.sourceRange) <= storage.length,
                  NSMaxRange(region.altTextRange) <= storage.length,
                  NSMaxRange(region.sourcePathRange) <= storage.length
            else { return nil }
            let imageSource = storage.substring(with: region.sourcePathRange)
            let key = RegionKey(
                location: region.sourceRange.location,
                length: region.sourceRange.length,
                source: imageSource
            )
            guard seen.insert(key).inserted else { return nil }
            return Region(
                key: key,
                sourceRange: region.sourceRange,
                paragraphRange: storage.paragraphRange(for: region.sourceRange),
                source: imageSource,
                altText: storage.substring(with: region.altTextRange),
                loadKey: LoadKey(source: imageSource, maximumPixelSize: maxPixels)
            )
        }
    }

    private func rebuildPresentation(forceReapply: Bool, in textView: MarkdownSTTextView) {
        guard !textView.hasMarkedText() else { return }
        guard let activePlan else { clearActivePresentation(in: textView); return }
        let paragraphCounts = Dictionary(grouping: activePlan.regions, by: \.paragraphRange).mapValues(\.count)
        var nextMarkers: [RegionKey: WYSIWYGImagePresentationMarker] = [:]
        var keysNeedingLoad: Set<LoadKey> = []

        for region in activePlan.regions where !activePlan.selection.touchesImageRange(region.sourceRange) {
            let outcome = outcomes[region.loadKey]
            if case .stayRaw = outcome { continue }
            if outcome == nil { keysNeedingLoad.insert(region.loadKey) }
            let canvasSize = WYSIWYGImagePresentationMetrics.canvasSize(
                availableWidth: activePlan.availableWidth,
                imageCountInParagraph: paragraphCounts[region.paragraphRange] ?? 1
            )
            let expectedSig = WYSIWYGImagePresentationMarker.expectedSignature(
                generation: generation, sourceRange: region.sourceRange,
                altText: region.altText, canvasSize: canvasSize, outcome: outcome
            )
            if let existing = appliedMarkers[region.key], existing.signature == expectedSig {
                nextMarkers[region.key] = existing
            } else {
                nextMarkers[region.key] = WYSIWYGImagePresentationMarker(
                    generation: generation, sourceRange: region.sourceRange, source: region.source,
                    altText: region.altText, canvasSize: canvasSize, outcome: outcome
                )
            }
        }

        let previousMarkers = Array(appliedMarkers.values)
        appliedMarkers = nextMarkers
        textView.applyWYSIWYGImagePresentationMarkers(
            Array(nextMarkers.values), replacing: previousMarkers,
            generation: generation, forceReapply: forceReapply
        )
        for key in keysNeedingLoad {
            scheduleLoad(for: key, in: textView)
        }
    }

    private func scheduleLoad(for key: LoadKey, in textView: MarkdownSTTextView) {
        guard inFlight[key] == nil, let configuration else { return }
        let id = UUID()
        let requestGeneration = generation
        let loader = configuration.loader
        let rootURL = configuration.rootURL
        let directory = configuration.documentDirectoryRelativePath
        let task = Task { [weak self, weak textView] in
            let outcome = await loader.loadThumbnail(
                rootURL: rootURL, documentDirectoryRelativePath: directory,
                source: key.source, maxPixelSize: key.maximumPixelSize
            )
            guard let self, let textView else { return }
            completeLoad(outcome, for: key, id: id, requestGeneration: requestGeneration, in: textView)
        }
        inFlight[key] = InFlightRequest(id: id, generation: requestGeneration, task: task)
    }

    private func completeLoad(
        _ outcome: EditorImageThumbnailOutcome,
        for key: LoadKey, id: UUID, requestGeneration: UInt64, in textView: MarkdownSTTextView
    ) {
        guard let request = inFlight[key], request.id == id, request.generation == requestGeneration else { return }
        inFlight[key] = nil
        guard generation == requestGeneration, self.textView === textView, configuration != nil else { return }
        outcomes[key] = outcome
        trimOutcomes()
        rebuildPresentation(forceReapply: false, in: textView)
    }

    private func trimOutcomes() {
        guard outcomes.count > Self.retainedOutcomeLimit else { return }
        let planned = Set(activePlan?.regions.map(\.loadKey) ?? [])
        for key in outcomes.keys where !planned.contains(key) {
            outcomes[key] = nil
            if outcomes.count <= Self.retainedOutcomeLimit { break }
        }
    }

    private func cancelAllRequests() {
        for request in inFlight.values {
            request.task.cancel()
        }
        inFlight.removeAll()
    }

    private func attachRefreshProxy(_ proxy: EditorImageThumbnailRefreshProxy?) {
        guard refreshProxy !== proxy else { return }
        refreshProxy?.detach(id: refreshAttachmentID)
        refreshProxy = proxy
        proxy?.attach(id: refreshAttachmentID) { [weak self] paths in self?.invalidate(paths: paths) }
    }

    private func invalidate(paths: Set<String>) {
        guard let textView else { return }
        let knownKeys = Set(outcomes.keys).union(inFlight.keys)
        var affected = Set(knownKeys.compactMap { key -> LoadKey? in
            if case let .ready(thumb)? = outcomes[key],
               paths.contains(thumb.resolvedWorkspaceRelativePath) { return key }
            return expectedWorkspaceRelativePath(for: key.source).flatMap { paths.contains($0) ? key : nil }
        })
        if let activePlan {
            affected.formUnion(activePlan.regions.compactMap { region in
                expectedWorkspaceRelativePath(for: region.source).flatMap { paths.contains($0) ? region.loadKey : nil }
            })
        }
        guard !affected.isEmpty else { return }
        for key in affected {
            outcomes[key] = nil
            inFlight[key]?.task.cancel()
            inFlight[key] = nil
        }
        if activePlan != nil { rebuildPresentation(forceReapply: false, in: textView) }
    }

    private func expectedWorkspaceRelativePath(for source: String) -> String? {
        guard let configuration, !source.hasPrefix("/") else { return nil }
        let combined = (configuration.documentDirectoryRelativePath as NSString).appendingPathComponent(source)
        return EditorImageThumbnailRefreshProxy.normalizedWorkspaceRelativePath(combined)
    }

    private func availableWidth(in textView: MarkdownSTTextView) -> CGFloat {
        let containerWidth = textView.textContainer.size.width - textView.textContainer.lineFragmentPadding * 2
        if containerWidth.isFinite, containerWidth > 1 { return containerWidth }
        return max(textView.bounds.width - (textView.gutterView?.frame.width ?? 0), 1)
    }
}

private extension NSRange {
    func touchesImageRange(_ imageRange: NSRange) -> Bool {
        length == 0
            ? (location >= imageRange.location && location <= NSMaxRange(imageRange))
            : NSIntersectionRange(self, imageRange).length > 0
    }
}
