import AppKit
import STTextView

/// Distinguishes ordinary viewport observation from explicit navigation.
public enum EditorScrollIntent: Equatable, Sendable {
    case viewportChanged(line: Int)
    case navigation(line: Int, documentIdentity: EditorDocumentIdentity)
}

/// Public scroll bridge exposing source-line concepts only (keeps STTextView inside EditorKit).
@MainActor
public final class EditorScrollProxy: ObservableObject {
    public var onScrollIntent: ((EditorScrollIntent) -> Void)?
    private var attachment: EditorScrollAttachment?

    public init() {}

    public func scrollToLine(_ line: Int) {
        attachment?.scrollToLine(line)
    }

    func emitVisibleLine(containingUTF16Offset offset: Int, in textView: STTextView) {
        guard attachment?.isAttached(to: textView) == true else { return }
        attachment?.emitVisibleLine(containingUTF16Offset: offset)
    }

    func emitNavigationLine(
        containingUTF16Offset offset: Int,
        documentIdentity: EditorDocumentIdentity,
        in textView: STTextView
    ) {
        guard attachment?.isAttached(to: textView) == true else { return }
        attachment?.emitNavigationLine(containingUTF16Offset: offset, documentIdentity: documentIdentity)
    }

    func attach(to textView: STTextView, observesBounds: Bool = true) {
        if attachment?.isAttached(to: textView) == true {
            attachment?.setObservesBounds(observesBounds)
            return
        }
        attachment?.detach()
        attachment = EditorScrollAttachment(textView: textView, proxy: self, observesBounds: observesBounds)
    }

    func detach() {
        attachment?.detach()
        attachment = nil
    }

    var lineIndexRebuildCount: Int {
        attachment?.lineIndexRebuildCount ?? 0
    }
}

@MainActor
private final class EditorScrollAttachment {
    private weak var textView: STTextView?
    private weak var proxy: EditorScrollProxy?
    private var boundsObserver: NotificationToken?
    private let lineIndexCache: EditorLineIndexCache
    private var lastEmittedLine: Int?

    var lineIndexRebuildCount: Int {
        lineIndexCache.rebuildCount
    }

    init(textView: STTextView, proxy: EditorScrollProxy, observesBounds: Bool) {
        self.textView = textView
        self.proxy = proxy
        lineIndexCache = EditorLineIndexCache.cache(for: textView)
        if observesBounds { attachBoundsObserver(to: textView) }
        emitVisibleLineIfNeeded()
    }

    func isAttached(to candidate: STTextView) -> Bool {
        textView === candidate
    }

    func setObservesBounds(_ observes: Bool) {
        if !observes {
            boundsObserver = nil
        } else if boundsObserver == nil, let textView {
            attachBoundsObserver(to: textView)
        }
    }

    func detach() {
        boundsObserver = nil
    }

    func scrollToLine(_ line: Int) {
        guard let textView else { return }
        let offset = lineIndexCache.currentIndex().utf16Offset(forOneBasedLine: line)
        let range = NSRange(location: offset, length: 0)
        textView.scrollRangeToVisible(range)
        alignVisibleTop(of: textView, to: range)
    }

    private func alignVisibleTop(of textView: STTextView, to range: NSRange) {
        guard let scrollView = textView.enclosingScrollView,
              let textRange = NSTextRange(range, in: textView.textContentManager)
        else { return }
        let clipView = scrollView.contentView
        let layoutManager = textView.textLayoutManager
        for pass in 0 ..< 4 {
            let lineTop: CGFloat
            if pass == 0 {
                lineTop = layoutManager.textViewportLayoutController.relocateViewport(to: textRange.location)
            } else if let frame = layoutManager.textSegmentFrame(in: textRange, type: .standard) {
                lineTop = frame.minY
            } else {
                return
            }
            var bounds = clipView.bounds
            bounds.origin.y += lineTop - textView.visibleRect.minY
            let target = clipView.constrainBoundsRect(bounds).origin
            guard pass == 0 || abs(target.y - clipView.bounds.origin.y) >= 0.5 else { return }
            clipView.scroll(to: target)
            scrollView.reflectScrolledClipView(clipView)
            textView.needsLayout = true
            textView.layoutSubtreeIfNeeded()
        }
    }

    private func attachBoundsObserver(to textView: STTextView) {
        guard let clipView = textView.enclosingScrollView?.contentView else { return }
        clipView.postsBoundsChangedNotifications = true
        boundsObserver = NotificationToken(NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification, object: clipView, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.emitVisibleLineIfNeeded() }
        })
    }

    func emitVisibleLine(containingUTF16Offset offset: Int) {
        emitVisibleLineIfNeeded(lineIndexCache.currentIndex().oneBasedLine(containingUTF16Offset: offset))
    }

    func emitNavigationLine(containingUTF16Offset offset: Int, documentIdentity: EditorDocumentIdentity) {
        let line = lineIndexCache.currentIndex().oneBasedLine(containingUTF16Offset: offset)
        lastEmittedLine = line
        proxy?.onScrollIntent?(.navigation(line: line, documentIdentity: documentIdentity))
    }

    private func emitVisibleLineIfNeeded() {
        guard let textView else { return }
        let offset = EditorVisibleTop.utf16Offset(in: textView) ?? 0
        emitVisibleLineIfNeeded(lineIndexCache.currentIndex().oneBasedLine(containingUTF16Offset: offset))
    }

    private func emitVisibleLineIfNeeded(_ line: Int) {
        guard line != lastEmittedLine else { return }
        lastEmittedLine = line
        proxy?.onScrollIntent?(.viewportChanged(line: line))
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
        let clipView = contentView
        let previousSize = clipView.frame.size
        let autoresizes = clipView.autoresizesSubviews
        clipView.autoresizesSubviews = false
        super.tile()
        var clipFrame = clipView.frame
        let width = min(gutter.thickness, clipFrame.width)
        gutter.frame = NSRect(x: clipFrame.minX, y: clipFrame.minY, width: width, height: clipFrame.height)
        clipFrame.origin.x += width
        clipFrame.size.width -= width
        clipView.frame = clipFrame
        clipView.autoresizesSubviews = autoresizes
        if autoresizes, clipView.frame.size != previousSize {
            clipView.resizeSubviews(withOldSize: previousSize)
        }
    }
}

/// Source UTF-16 offset at the top edge of the visible editor area (excluding TextKit's prefetch band).
enum EditorVisibleTop {
    @MainActor
    static func utf16Offset(in textView: STTextView) -> Int? {
        let layoutManager = textView.textLayoutManager
        let contentManager = textView.textContentManager
        let documentStart = contentManager.documentRange.location
        guard let viewportRange = layoutManager.textViewportLayoutController.viewportRange else { return nil }
        let visibleTop = max(0, textView.visibleRect.minY)
        var topLocation: NSTextLocation?
        layoutManager.enumerateTextLayoutFragments(from: viewportRange.location) { fragment in
            guard fragment.rangeInElement.location.compare(viewportRange.endLocation) == .orderedAscending else {
                return false
            }
            if fragment.layoutFragmentFrame.maxY > visibleTop {
                topLocation = fragment.rangeInElement.location
                return false
            }
            return true
        }
        let offset = contentManager.offset(from: documentStart, to: topLocation ?? viewportRange.location)
        return offset == NSNotFound ? nil : offset
    }
}
