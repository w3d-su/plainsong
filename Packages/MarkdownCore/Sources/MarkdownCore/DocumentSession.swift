import Combine
import Foundation

/// The kind of file a document session edits. Drives editor grammar selection
/// and the preview pipeline variant (project-reference.md §6.2, §7.2).
public enum FileKind: String, CaseIterable, Codable, Sendable {
    case markdown
    case mdx

    public static let markdownExtensions: Set<String> = ["md", "markdown"]
    public static let mdxExtensions: Set<String> = ["mdx"]

    public init?(fileExtension: String) {
        let ext = fileExtension.lowercased()
        if Self.markdownExtensions.contains(ext) {
            self = .markdown
        } else if Self.mdxExtensions.contains(ext) {
            self = .mdx
        } else {
            return nil
        }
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
        guard location != NSNotFound else { return NSRange(location: 0, length: 0) }
        let start = min(max(0, location), max(0, limit))
        guard length > 0, start < limit else { return NSRange(location: start, length: 0) }
        let available = location < 0 ? max(0, length + location) : length
        return NSRange(location: start, length: min(available, limit - start))
    }
}

/// Immutable document state for downstream packages that should not mutate a session.
public struct DocumentSnapshot: Sendable, Equatable {
    public let text: String
    public let version: Int
    public let fileKind: FileKind
    public let fileURL: URL?
    public let isDirty: Bool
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
        self.text = text
        self.version = version
        self.fileKind = fileKind
        self.fileURL = fileURL
        self.isDirty = isDirty
        availableStatistics = statistics
    }
}

/// Renderable document state delivered on the preview-only text channel.
public struct DocumentTextChange: Sendable, Equatable {
    public let text: String
    public let version: Int
    public let fileKind: FileKind
    public let fileURL: URL?

    public init(text: String, version: Int, fileKind: FileKind, fileURL: URL?) {
        self.text = text
        self.version = version
        self.fileKind = fileKind
        self.fileURL = fileURL
    }
}

/// A full-source transition prepared away from the main actor.
public struct DocumentSessionTextTransition: Sendable {
    fileprivate let sourceRevision: Int
    fileprivate let destinationText: String
    fileprivate let destinationDiffers: Bool
    fileprivate let destinationStatistics: TextStatistics

    public var changesText: Bool {
        destinationDiffers
    }

    public init(sourceText: String, sourceRevision: Int, destinationText: String) {
        self.sourceRevision = sourceRevision
        self.destinationText = destinationText
        destinationDiffers = !ExactSourceText.matches(sourceText, destinationText)
        destinationStatistics = TextStatistics(text: destinationText)
    }
}

/// Main-actor document model for one editable Markdown or MDX file.
@MainActor
public final class DocumentSession: ObservableObject {
    public private(set) var text: String
    public private(set) var version: Int
    @Published public private(set) var fileURL: URL?
    @Published public private(set) var fileKind: FileKind
    @Published public private(set) var isDirty: Bool
    @Published public private(set) var availableStatistics: TextStatistics?
    public var statistics: TextStatistics {
        availableStatistics ?? TextStatistics(text: text)
    }

    private(set) var statisticsTask: Task<Void, Never>?
    public private(set) var savedText: String?
    private var textChangeContinuations: [UUID: AsyncStream<DocumentTextChange>.Continuation] = [:]

    public var snapshot: DocumentSnapshot {
        DocumentSnapshot(
            text: text, version: version, fileKind: fileKind,
            fileURL: fileURL, isDirty: isDirty, statistics: availableStatistics
        )
    }

    public var currentTextChange: DocumentTextChange {
        DocumentTextChange(text: text, version: version, fileKind: fileKind, fileURL: fileURL)
    }

    public convenience init(
        text: String = "",
        url: URL? = nil,
        fileKind: FileKind? = nil,
        isDirty: Bool = false
    ) {
        self.init(text: text, url: url, fileKind: fileKind, isDirty: isDirty, statistics: TextStatistics(text: text))
    }

    public convenience init(
        opening text: String,
        url: URL,
        fileKind: FileKind,
        onStatisticsReady: (@MainActor @Sendable (DocumentSession) -> Void)? = nil
    ) {
        guard text.utf8.count >= 64 * 1024 else {
            self.init(text: text, url: url, fileKind: fileKind)
            return
        }
        self.init(text: text, url: url, fileKind: fileKind, isDirty: false, statistics: nil)
        scheduleStatisticsCount(debounced: false, onReady: onStatisticsReady)
    }

    public func scheduleStatisticsRefreshAfterEdit(
        onReady: (@MainActor @Sendable (DocumentSession) -> Void)? = nil
    ) {
        scheduleStatisticsCount(debounced: true, onReady: onReady)
    }

    private func scheduleStatisticsCount(
        debounced: Bool,
        onReady: (@MainActor @Sendable (DocumentSession) -> Void)? = nil
    ) {
        cancelStatisticsTask()
        let source = text
        statisticsTask = Task.detached(priority: .utility) { [weak self] in
            if debounced {
                do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            }
            guard let counts = TextStatistics.countUnlessCancelled(source) else { return }
            await MainActor.run { [weak self] in
                guard !Task.isCancelled, let session = self else { return }
                session.statisticsTask = nil
                session.applyStatistics(counts)
                onReady?(session)
            }
        }
    }

    deinit {
        statisticsTask?.cancel()
        for continuation in textChangeContinuations.values {
            continuation.finish()
        }
    }

    private init(text: String, url: URL?, fileKind: FileKind?, isDirty: Bool, statistics: TextStatistics?) {
        self.text = text
        version = 0
        fileURL = url
        self.fileKind = fileKind ?? url.flatMap(FileKind.init(url:)) ?? .markdown
        self.isDirty = isDirty
        availableStatistics = statistics
        savedText = isDirty ? nil : text
    }

    public func textChanges(includeCurrent: Bool = true) -> AsyncStream<DocumentTextChange> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let id = UUID()
            textChangeContinuations[id] = continuation
            if includeCurrent { continuation.yield(currentTextChange) }
            continuation.onTermination = { [weak self] _ in
                Task { @MainActor [weak self] in self?.textChangeContinuations[id] = nil }
            }
        }
    }

    public func replaceText(_ newText: String, refreshStatistics: Bool = true) {
        guard !ExactSourceText.matches(newText, text) else { return }
        cancelStatisticsTask()
        text = newText
        if refreshStatistics { self.refreshStatistics() }
        let newIsDirty = savedText.map { !ExactSourceText.matches($0, newText) } ?? true
        if isDirty != newIsDirty { isDirty = newIsDirty }
        version += 1
        emitTextChange()
    }

    public func replaceTextFromAuthorizedEditor(_ newText: String, refreshStatistics: Bool = true) {
        replaceText(newText, refreshStatistics: refreshStatistics)
    }

    public func refreshStatistics() {
        applyStatistics(TextStatistics(text: text))
    }

    public func applyStatistics(_ newStatistics: TextStatistics) {
        cancelStatisticsTask()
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
        let newIsDirty = !ExactSourceText.matches(newSavedText, text)
        if isDirty != newIsDirty { isDirty = newIsDirty }
    }

    public func invalidateSavedText() {
        savedText = nil
        if !isDirty { isDirty = true }
    }

    public func relocate(to newURL: URL) {
        applyState(text: text, url: newURL, fileKind: FileKind(url: newURL) ?? fileKind, isDirty: isDirty)
    }

    public func reset(
        text newText: String,
        url newURL: URL?,
        fileKind newFileKind: FileKind,
        isDirty newIsDirty: Bool,
        statistics precomputedStatistics: TextStatistics? = nil
    ) {
        applyState(
            text: newText, url: newURL, fileKind: newFileKind,
            isDirty: newIsDirty, statistics: precomputedStatistics
        )
        savedText = newIsDirty ? nil : newText
    }

    @discardableResult
    public func reset(
        precomputedTextTransition transition: DocumentSessionTextTransition,
        url newURL: URL?,
        fileKind newFileKind: FileKind,
        isDirty newIsDirty: Bool
    ) -> Bool {
        guard version == transition.sourceRevision else { return false }
        applyState(
            text: transition.destinationText, url: newURL, fileKind: newFileKind,
            isDirty: newIsDirty, statistics: transition.destinationStatistics,
            knownTextChanged: transition.destinationDiffers
        )
        savedText = newIsDirty ? nil : transition.destinationText
        return true
    }

    private func applyState(
        text newText: String,
        url newURL: URL?,
        fileKind newFileKind: FileKind,
        isDirty newIsDirty: Bool,
        statistics precomputedStatistics: TextStatistics? = nil,
        knownTextChanged: Bool? = nil
    ) {
        let textChanged = knownTextChanged ?? !ExactSourceText.matches(text, newText)
        let renderableStateChanged = textChanged || fileURL != newURL || fileKind != newFileKind
        if renderableStateChanged { version += 1 }
        if textChanged {
            let counts = precomputedStatistics ?? TextStatistics(text: newText)
            if availableStatistics == counts, fileURL == newURL, fileKind == newFileKind, isDirty == newIsDirty {
                objectWillChange.send()
            }
            text = newText
            applyStatistics(counts)
        } else if let precomputedStatistics, availableStatistics == nil {
            applyStatistics(precomputedStatistics)
        }
        if fileURL != newURL { fileURL = newURL }
        if fileKind != newFileKind { fileKind = newFileKind }
        if isDirty != newIsDirty { isDirty = newIsDirty }
        if renderableStateChanged { emitTextChange() }
    }

    private func cancelStatisticsTask() {
        statisticsTask?.cancel()
        statisticsTask = nil
    }

    private func emitTextChange() {
        let change = currentTextChange
        for continuation in textChangeContinuations.values {
            continuation.yield(change)
        }
    }
}
