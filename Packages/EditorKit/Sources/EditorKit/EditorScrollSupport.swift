import AppKit
import MarkdownCore
import STTextView

typealias EditorLineNumberGutterDigits = LineNumberGutterDigits
typealias EditorLineNumberGutterLayout = LineNumberGutterLayout

/// Shared incremental source-line index driven by `NSTextStorage.didProcessEditingNotification`
/// using `mutableString` directly (O(edit), zero full-buffer String bridging).
@MainActor
final class EditorLineIndexCache {
    private weak var textView: STTextView?
    private var index: EditorScrollLineIndex?, storageObserver, fallbackObserver: NotificationToken?
    /// Runs after the cache has accounted for each text change (the line-number gutter).
    var textDidChangeHandler: (() -> Void)?
    /// Full scans of the document; typing must not add any.
    private(set) var rebuildCount = 0

    init(textView: STTextView) {
        self.textView = textView
        let center = NotificationCenter.default
        if let storage = MarkdownTextView.textStorage(of: textView) {
            storageObserver = NotificationToken(center.addObserver(
                forName: NSTextStorage.didProcessEditingNotification, object: storage, queue: nil
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let tv = self.textView, let live = MarkdownTextView.textStorage(of: tv),
                          live.editedMask.contains(.editedCharacters), var current = self.index else { return }
                    self.index = nil
                    let ed = live.editedRange, prev = ed.length - live.changeInLength, src = live.mutableString
                    // A replacement this long is always refused, so do not copy it out of the storage first.
                    if ed.location != NSNotFound, prev >= 0, NSMaxRange(ed) <= src.length,
                       ed.length <= EditorScrollLineIndex.incrementalReplacementLimit,
                       current.replaceCharacters(in: NSRange(ed.location, prev), with: src.substring(with: ed)),
                       current.textUTF16Count == src.length { self.index = current }
                }
            })
        }
        fallbackObserver = NotificationToken(center.addObserver(
            forName: STTextView.textDidChangeNotification, object: textView, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.storageObserver == nil { self.index = nil }
                self.textDidChangeHandler?()
            }
        })
    }

    /// The text view's own cache when it has one; a plain STTextView gets a private one.
    static func cache(for textView: STTextView) -> EditorLineIndexCache {
        (textView as? MarkdownSTTextView)?.lineIndexCache ?? EditorLineIndexCache(textView: textView)
    }

    /// `range` in pre-edit UTF-16 offsets. Call once per native replacement.
    func textWillChange(in range: NSRange, replacementString: String) {
        guard storageObserver == nil, var current = index else { return }
        index = nil
        if current.replaceCharacters(in: range, with: replacementString) { index = current }
    }

    func currentIndex() -> EditorScrollLineIndex {
        let text: NSString = textView.map {
            MarkdownTextView.textStorage(of: $0)?.mutableString ?? ($0.text ?? "") as NSString
        } ?? ""
        if let index, index.textUTF16Count == text.length { return index }
        let rebuilt = EditorScrollLineIndex(utf16: text)
        rebuildCount += 1
        index = rebuilt
        return rebuilt
    }
}

/// Distinguishes ordinary viewport observation from explicit navigation.
public enum EditorScrollIntent: Equatable, Sendable {
    case viewportChanged(line: Int), navigation(line: Int, documentIdentity: EditorDocumentIdentity)
}

/// Public scroll bridge exposing source-line concepts only (keeps STTextView inside EditorKit).
@MainActor
public final class EditorScrollProxy: ObservableObject {
    public var onScrollIntent: ((EditorScrollIntent) -> Void)?
    private weak var textView: STTextView?
    private var boundsObserver: NotificationToken?, lineIndexCache: EditorLineIndexCache?, lastEmittedLine: Int?
    /// Full scans of the attached text view's shared line index; typing must not add any.
    var lineIndexRebuildCount: Int {
        lineIndexCache?.rebuildCount ?? 0
    }

    public init() {}

    public func scrollToLine(_ line: Int) {
        guard let tv = textView, let cache = lineIndexCache else { return }
        let range = NSRange(cache.currentIndex().utf16Offset(forOneBasedLine: line), 0)
        tv.scrollRangeToVisible(range)
        guard let scroll = tv.enclosingScrollView,
              let tr = NSTextRange(range, in: tv.textContentManager) else { return }
        let clip = scroll.contentView, lm = tv.textLayoutManager
        for pass in 0 ..< 4 {
            let lineTop: CGFloat
            if pass == 0 {
                lineTop = lm.textViewportLayoutController.relocateViewport(to: tr.location)
            } else if let frame = lm.textSegmentFrame(in: tr, type: .standard) {
                lineTop = frame.minY
            } else { return }
            var bounds = clip.bounds
            bounds.origin.y += lineTop - tv.visibleRect.minY
            let target = clip.constrainBoundsRect(bounds).origin
            guard pass == 0 || abs(target.y - clip.bounds.origin.y) >= 0.5 else { return }
            clip.scroll(to: target)
            scroll.reflectScrolledClipView(clip)
            tv.needsLayout = true
            tv.layoutSubtreeIfNeeded()
        }
    }

    func emitVisibleLine(containingUTF16Offset offset: Int, in textView: STTextView) {
        guard self.textView === textView, let cache = lineIndexCache else { return }
        let line = cache.currentIndex().oneBasedLine(containingUTF16Offset: offset)
        if line != lastEmittedLine {
            lastEmittedLine = line
            onScrollIntent?(.viewportChanged(line: line))
        }
    }

    func emitNavigationLine(
        containingUTF16Offset offset: Int, documentIdentity: EditorDocumentIdentity, in textView: STTextView
    ) {
        guard self.textView === textView, let cache = lineIndexCache else { return }
        let line = cache.currentIndex().oneBasedLine(containingUTF16Offset: offset)
        lastEmittedLine = line
        onScrollIntent?(.navigation(line: line, documentIdentity: documentIdentity))
    }

    func attach(to textView: STTextView) {
        if self.textView !== textView {
            boundsObserver = nil
            self.textView = textView
            lastEmittedLine = nil
            lineIndexCache = EditorLineIndexCache.cache(for: textView)
            emitVisibleLine(containingUTF16Offset: EditorVisibleTop.utf16Offset(in: textView) ?? 0, in: textView)
        }
        guard boundsObserver == nil, let clip = textView.enclosingScrollView?.contentView else { return }
        clip.postsBoundsChangedNotifications = true
        boundsObserver = NotificationToken(NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification, object: clip, queue: .main
        ) { [weak self, weak textView] _ in
            Task { @MainActor [weak self, weak textView] in
                if let tv = textView {
                    self?.emitVisibleLine(containingUTF16Offset: EditorVisibleTop.utf16Offset(in: tv) ?? 0, in: tv)
                }
            }
        })
    }

    func detach() {
        boundsObserver = nil
        textView = nil
        lineIndexCache = nil
        lastEmittedLine = nil
    }
}

/// Tiles the line-number gutter left of the clip view without horizontal scrolling.
@MainActor
final class EditorScrollView: NSScrollView {
    var lineNumberGutter: EditorLineNumberGutterView? {
        didSet {
            guard oldValue !== lineNumberGutter else { return }
            oldValue?.removeFromSuperview()
            if let lineNumberGutter { addSubview(lineNumberGutter) }
            tile()
        }
    }

    override func tile() {
        guard let gutter = lineNumberGutter else {
            super.tile()
            return
        }
        let clip = contentView, prevSize = clip.frame.size, auto = clip.autoresizesSubviews
        clip.autoresizesSubviews = false
        super.tile()
        var frame = clip.frame
        let width = min(gutter.thickness, frame.width)
        gutter.frame = NSRect(x: frame.minX, y: frame.minY, width: width, height: frame.height)
        frame.origin.x += width
        frame.size.width -= width
        clip.frame = frame
        clip.autoresizesSubviews = auto
        if auto, clip.frame.size != prevSize { clip.resizeSubviews(withOldSize: prevSize) }
    }
}

/// Source UTF-16 offset at the top edge of the visible editor area (excluding TextKit's prefetch band).
enum EditorVisibleTop {
    /// UTF-16 offset of the first layout fragment that reaches below the visible top.
    ///
    /// STTextView's content view keeps the text view's vertical origin and height, so
    /// layout fragment frames and the text view's visible rect share one y axis (STTextView
    /// passes the content view's visible rect to TextKit as viewport bounds unchanged).
    /// Only fragments inside the laid-out viewport are visited.
    @MainActor
    static func utf16Offset(in textView: STTextView) -> Int? {
        let lm = textView.textLayoutManager, cm = textView.textContentManager
        guard let vp = lm.textViewportLayoutController.viewportRange else { return nil }
        let top = max(0, textView.visibleRect.minY)
        var topLoc: NSTextLocation?
        lm.enumerateTextLayoutFragments(from: vp.location) { frag in
            guard frag.rangeInElement.location.compare(vp.endLocation) == .orderedAscending else { return false }
            if frag.layoutFragmentFrame.maxY > top {
                topLoc = frag.rangeInElement.location
                return false
            }
            return true
        }
        let off = cm.offset(from: cm.documentRange.location, to: topLoc ?? vp.location)
        return off == NSNotFound ? nil : off
    }
}

/// Releases TextKit 2's cached text elements below the viewport once scrolling settles.
/// Tracks `highestPotentiallyCachedOffset` so sustained typing at the top schedules zero idle trim tasks.
@MainActor
final class EditorTextElementCacheTrimmer {
    static let settleNanoseconds: UInt64 = 400_000_000, chunkLength = 32768, minimumTrimLength = 32768
    private static let margin = 8192

    private var task: Task<Void, Never>?, highestPotentiallyCachedOffset: Int?
    /// UTF-16 length of requested trim ranges since creation (diagnostics and tests).
    private(set) var trimmedLength = 0
    var probeHandler: ((String, NSRange?) -> Void)?

    deinit { task?.cancel() }
    func reset() {
        task?.cancel()
        task = nil
        highestPotentiallyCachedOffset = nil
    }

    func cancel() {
        probeHandler?("cancel", nil)
        task?.cancel()
        task = nil
    }

    /// Restarts the settle delay; edits and scrolling report a new visible range first.
    func visibleRangeDidChange(_ visibleRange: NSRange, in textView: STTextView, canTrim: @escaping () -> Bool) {
        if visibleRange.location != NSNotFound, let high = highestPotentiallyCachedOffset {
            let len = MarkdownTextView.textStorage(of: textView)?.length ?? 0
            let keep = Self.keepEnd(for: visibleRange, length: len), sel = textView.selectedRange()
            let selEnd = sel.location != NSNotFound ? min(len, NSMaxRange(sel) + Self.margin) : 0
            let updated = min(len, max(high, keep, selEnd))
            highestPotentiallyCachedOffset = updated
            if updated - keep < Self.minimumTrimLength {
                task?.cancel()
                task = nil
                return
            }
        }
        task?.cancel()
        probeHandler?("schedule", visibleRange)
        task = Task { [weak self, weak textView] in
            await self?.runTrimLoop(visibleRange: visibleRange, textView: textView, canTrim: canTrim)
        }
    }

    private static func keepEnd(for visible: NSRange, length: Int) -> Int {
        min(length, NSMaxRange(visible) + max(visible.length, margin))
    }

    private func runTrimLoop(visibleRange: NSRange, textView: STTextView?, canTrim: @escaping () -> Bool) async {
        do {
            try await Task.sleep(nanoseconds: Self.settleNanoseconds)
            probeHandler?("start", visibleRange)
            let initLen = textView.flatMap { MarkdownTextView.textStorage(of: $0)?.length } ?? 0
            var end = min(initLen, highestPotentiallyCachedOffset ?? initLen), highestRemaining = 0
            while let tv = textView, let range = Self.nextChunk(below: visibleRange, endingAt: end, in: tv) {
                probeHandler?("trim", range)
                guard canTrim(), let safe = Self.protectedChunk(range, in: tv), Self.trim(safe, in: tv) else {
                    probeHandler?("refused", range)
                    return
                }
                if NSMaxRange(safe) < end { highestRemaining = max(highestRemaining, end) }
                trimmedLength += safe.length
                probeHandler?("trimmed", safe)
                end = safe.location
                // Let input and display run between chunks.
                try await Task.sleep(nanoseconds: 1_000_000)
            }
            if let tv = textView {
                let len = MarkdownTextView.textStorage(of: tv)?.length ?? 0
                highestPotentiallyCachedOffset = max(Self.keepEnd(for: visibleRange, length: len), highestRemaining)
            }
            probeHandler?("complete", visibleRange)
        } catch { probeHandler?("cancelled", visibleRange) }
    }

    /// The next range to release, walking back from `end` to a margin below the viewport.
    static func nextChunk(below visibleRange: NSRange, endingAt end: Int, in textView: STTextView) -> NSRange? {
        guard let len = MarkdownTextView.textStorage(of: textView)?.length,
              visibleRange.location != NSNotFound else { return nil }
        let keep = keepEnd(for: visibleRange, length: len), clampedEnd = min(end, len)
        guard clampedEnd - keep >= (clampedEnd == len ? minimumTrimLength : 1) else { return nil }
        let start = max(keep, clampedEnd - chunkLength)
        return NSRange(start, clampedEnd - start)
    }

    /// Recheck native layout and selection immediately before each attribute edit, in
    /// the same main-actor turn. Keep the viewport prefix and the selected paragraphs
    /// with an 8192-character margin. An old offscreen caret does not protect all text
    /// before it: skip its protected interval and continue the descending pass above it.
    /// The returned range can precede the proposed range, so callers advance using its
    /// actual location. A missing or empty native viewport cannot admit a trim.
    static func protectedChunk(_ range: NSRange, in textView: STTextView) -> NSRange? {
        guard let storage = MarkdownTextView.textStorage(of: textView),
              let vp = textView.textLayoutManager.textViewportLayoutController.viewportRange, !vp.isEmpty
        else { return nil }
        let len = storage.length
        guard range.length > 0, range.fits(inUTF16Length: len) else { return nil }
        let cm = textView.textContentManager, doc = cm.documentRange.location
        let vpStart = cm.offset(from: doc, to: vp.location), vpEnd = cm.offset(from: doc, to: vp.endLocation)
        guard vpStart != NSNotFound, vpEnd != NSNotFound, vpStart >= 0, vpEnd > vpStart,
              vpEnd <= len else { return nil }
        let keep = keepEnd(for: NSRange(vpStart, vpEnd - vpStart), length: len), end = NSMaxRange(range)
        guard end - keep >= (end == len ? minimumTrimLength : 1) else { return nil }
        let start = max(range.location, end - chunkLength, keep), sel = textView.selectedRange()
        if sel.location != NSNotFound {
            guard sel.fits(inUTF16Length: len) else { return nil }
            let para = storage.mutableString.paragraphRange(for: sel)
            let pLo = max(0, para.location - margin), pHi = min(len, NSMaxRange(para) + margin)
            if end > pHi {
                let lo = max(start, pHi)
                return NSRange(lo, end - lo)
            }
            if end > pLo {
                guard pLo > keep else { return nil }
                let pre = max(keep, pLo - chunkLength)
                return NSRange(pre, pLo - pre)
            }
        }
        return NSRange(start, end - start)
    }

    @discardableResult
    static func trim(_ range: NSRange, in textView: STTextView) -> Bool {
        guard !textView.hasMarkedText(), let storage = MarkdownTextView.textStorage(of: textView),
              storage.editedMask.isEmpty, NSMaxRange(range) <= storage.length else { return false }
        storage.beginEditing()
        storage.edited(.editedAttributes, range: range, changeInLength: 0)
        storage.endEditing()
        return true
    }
}
