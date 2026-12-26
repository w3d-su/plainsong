import Combine
import Foundation

/// The kind of file a document session edits.
public enum FileKind: String, CaseIterable, Codable, Sendable {
    case markdown, mdx
    public static let markdownExtensions: Set<String> = ["md", "markdown"]
    public static let mdxExtensions: Set<String> = ["mdx"]

    public init?(fileExtension: String) {
        let ext = fileExtension.lowercased()
        if Self.markdownExtensions.contains(ext) {
            self = .markdown
        } else if Self.mdxExtensions.contains(ext) {
            self = .mdx
        } else { return nil }
    }

    public init?(url: URL) {
        self.init(fileExtension: url.pathExtension)
    }
}

public extension NSRange {
    func fits(inUTF16Length limit: Int) -> Bool {
        location != NSNotFound && location >= 0 && location <= limit && length >= 0 && length <= limit - location
    }

    func clipped(toUTF16Length limit: Int) -> NSRange {
        guard location != NSNotFound else { return NSRange(0, 0) }
        let start = min(max(0, location), max(0, limit))
        guard length > 0, start < limit else { return NSRange(start, 0) }
        return NSRange(start, min(location < 0 ? max(0, length + location) : length, limit - start))
    }
}

public struct DocumentSnapshot: Sendable, Equatable {
    public let text: String, version: Int, fileKind: FileKind, fileURL: URL?, isDirty: Bool
    public let availableStatistics: TextStatistics?
    public var statistics: TextStatistics {
        availableStatistics ?? TextStatistics(text: text)
    }

    public init(
        text: String,
        version: Int,
        fileKind: FileKind,
        fileURL: URL?,
        isDirty: Bool,
        statistics: TextStatistics?
    ) {
        self.text = text; self.version = version; self.fileKind = fileKind
        self.fileURL = fileURL; self.isDirty = isDirty; availableStatistics = statistics
    }
}

public struct DocumentTextChange: Sendable, Equatable {
    public let text: String, version: Int, fileKind: FileKind, fileURL: URL?
    public init(text: String, version: Int, fileKind: FileKind, fileURL: URL?) {
        self.text = text; self.version = version; self.fileKind = fileKind; self.fileURL = fileURL
    }
}

public struct DocumentSessionTextTransition: Sendable {
    fileprivate let sourceRevision: Int, destinationText: String, destinationDiffers: Bool,
                    destinationStatistics: TextStatistics
    public var changesText: Bool {
        destinationDiffers
    }

    public init(sourceText: String, sourceRevision: Int, destinationText: String) {
        self.sourceRevision = sourceRevision; self.destinationText = destinationText
        destinationDiffers = !ExactSourceText.matches(sourceText, destinationText)
        destinationStatistics = TextStatistics(text: destinationText)
    }
}

@MainActor
public final class DocumentSession: ObservableObject {
    public private(set) var text: String, version = 0, savedText: String?
    @Published public private(set) var fileURL: URL?
    @Published public private(set) var fileKind: FileKind
    @Published public private(set) var isDirty: Bool
    @Published public private(set) var availableStatistics: TextStatistics?
    public var statistics: TextStatistics {
        availableStatistics ?? TextStatistics(text: text)
    }

    private(set) var statisticsTask: Task<Void, Never>?
    private var continuations: [UUID: AsyncStream<DocumentTextChange>.Continuation] = [:]

    public var snapshot: DocumentSnapshot {
        DocumentSnapshot(
            text: text,
            version: version,
            fileKind: fileKind,
            fileURL: fileURL,
            isDirty: isDirty,
            statistics: availableStatistics
        )
    }

    public var currentTextChange: DocumentTextChange {
        DocumentTextChange(text: text, version: version, fileKind: fileKind, fileURL: fileURL)
    }

    public convenience init(text: String = "", url: URL? = nil, fileKind: FileKind? = nil, isDirty: Bool = false) {
        self.init(text: text, url: url, fileKind: fileKind, isDirty: isDirty, statistics: TextStatistics(text: text))
    }

    public convenience init(
        opening text: String, url: URL, fileKind: FileKind,
        onStatisticsReady: (@MainActor @Sendable (DocumentSession) -> Void)? = nil
    ) {
        guard text.utf8.count >= 64 * 1024 else { self.init(text: text, url: url, fileKind: fileKind); return }
        self.init(text: text, url: url, fileKind: fileKind, isDirty: false, statistics: nil)
        scheduleStatisticsCount(debounced: false, onReady: onStatisticsReady)
    }

    private init(text: String, url: URL?, fileKind: FileKind?, isDirty: Bool, statistics: TextStatistics?) {
        self.text = text; fileURL = url
        self.fileKind = fileKind ?? url.flatMap(FileKind.init(url:)) ?? .markdown
        self.isDirty = isDirty; availableStatistics = statistics; savedText = isDirty ? nil : text
    }

    deinit { statisticsTask?.cancel(); continuations.values.forEach { $0.finish() } }

    public func scheduleStatisticsRefreshAfterEdit(onReady: (@MainActor @Sendable (DocumentSession) -> Void)? = nil) {
        scheduleStatisticsCount(debounced: true, onReady: onReady)
    }

    private func scheduleStatisticsCount(debounced: Bool, onReady: (@MainActor @Sendable (DocumentSession) -> Void)?) {
        statisticsTask?.cancel(); statisticsTask = nil
        let source = text
        statisticsTask = Task.detached(priority: .utility) { [weak self] in
            if debounced { do { try await Task.sleep(for: .milliseconds(300)) } catch { return } }
            guard let counts = TextStatistics.countUnlessCancelled(source) else { return }
            await MainActor.run { [weak self] in
                guard !Task.isCancelled, let session = self else { return }
                session.statisticsTask = nil; session.applyStatistics(counts); onReady?(session)
            }
        }
    }

    public func textChanges(includeCurrent: Bool = true) -> AsyncStream<DocumentTextChange> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { cont in
            let id = UUID(); continuations[id] = cont
            if includeCurrent { cont.yield(currentTextChange) }
            cont.onTermination = { [weak self] _ in Task { @MainActor [weak self] in self?.continuations[id] = nil } }
        }
    }

    public func replaceText(_ newText: String, refreshStatistics: Bool = true) {
        guard !ExactSourceText.matches(newText, text) else { return }
        statisticsTask?.cancel(); statisticsTask = nil; text = newText
        if refreshStatistics { self.refreshStatistics() }
        let dirty = savedText.map { !ExactSourceText.matches($0, newText) } ?? true
        if isDirty != dirty { isDirty = dirty }
        version += 1; emitTextChange()
    }

    public func replaceTextFromAuthorizedEditor(_ newText: String, refreshStatistics: Bool = true) {
        replaceText(newText, refreshStatistics: refreshStatistics)
    }

    public func refreshStatistics() {
        applyStatistics(TextStatistics(text: text))
    }

    public func applyStatistics(_ newStatistics: TextStatistics) {
        statisticsTask?.cancel(); statisticsTask = nil
        if availableStatistics != newStatistics { availableStatistics = newStatistics }
    }

    public func markSaved(text savedText: String, url savedURL: URL?) {
        applyState(
            text: savedText,
            url: savedURL,
            fileKind: savedURL.flatMap(FileKind.init(url:)) ?? fileKind,
            isDirty: false
        )
        self.savedText = savedText
    }

    public func rebaseSavedText(to newSavedText: String) {
        savedText = newSavedText
        let dirty = !ExactSourceText.matches(newSavedText, text)
        if isDirty != dirty { isDirty = dirty }
    }

    public func invalidateSavedText() {
        savedText = nil; if !isDirty { isDirty = true }
    }

    public func relocate(to newURL: URL) {
        applyState(text: text, url: newURL, fileKind: FileKind(url: newURL) ?? fileKind, isDirty: isDirty)
    }

    public func reset(
        text newText: String, url newURL: URL?, fileKind newFileKind: FileKind,
        isDirty newIsDirty: Bool, statistics precomputedStatistics: TextStatistics? = nil
    ) {
        applyState(
            text: newText,
            url: newURL,
            fileKind: newFileKind,
            isDirty: newIsDirty,
            statistics: precomputedStatistics
        )
        savedText = newIsDirty ? nil : newText
    }

    @discardableResult
    public func reset(
        precomputedTextTransition transition: DocumentSessionTextTransition,
        url newURL: URL?, fileKind newFileKind: FileKind, isDirty newIsDirty: Bool
    ) -> Bool {
        guard version == transition.sourceRevision else { return false }
        applyState(
            text: transition.destinationText, url: newURL, fileKind: newFileKind, isDirty: newIsDirty,
            statistics: transition.destinationStatistics, knownTextChanged: transition.destinationDiffers
        )
        savedText = newIsDirty ? nil : transition.destinationText
        return true
    }

    private func applyState(
        text newText: String, url newURL: URL?, fileKind newFileKind: FileKind, isDirty newIsDirty: Bool,
        statistics precomputed: TextStatistics? = nil, knownTextChanged: Bool? = nil
    ) {
        let textChanged = knownTextChanged ?? !ExactSourceText.matches(text, newText)
        let renderableChanged = textChanged || fileURL != newURL || fileKind != newFileKind
        if renderableChanged { version += 1 }
        if textChanged {
            let counts = precomputed ?? TextStatistics(text: newText)
            if availableStatistics == counts, fileURL == newURL, fileKind == newFileKind, isDirty == newIsDirty {
                objectWillChange.send()
            }
            text = newText; applyStatistics(counts)
        } else if let precomputed, availableStatistics == nil { applyStatistics(precomputed) }
        if fileURL != newURL { fileURL = newURL }
        if fileKind != newFileKind { fileKind = newFileKind }
        if isDirty != newIsDirty { isDirty = newIsDirty }
        if renderableChanged { emitTextChange() }
    }

    private func emitTextChange() {
        let change = currentTextChange
        continuations.values.forEach { $0.yield(change) }
    }
}
