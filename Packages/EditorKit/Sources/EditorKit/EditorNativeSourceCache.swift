import AppKit
import MarkdownCore

/// Reuse the last native copy of this storage for one processed character edit.
/// The session can reconcile a different source, and proposed edits can change during input.
@MainActor
final class EditorNativeSourceCache {
    private struct Edit {
        let previous: NSRange
        let current: NSRange
        let storageLength: Int
    }

    private weak var storage: NSTextStorage?
    private var observer: NotificationToken?
    private var source: String?
    private var sourceLength = 0
    private var edit: Edit?
    private(set) var incrementalCopies = 0

    func copy(from storage: NSTextStorage) -> String? {
        // An open storage transaction can contain changes we haven't observed yet.
        guard storage.length >= 4096, storage.editedMask.isEmpty else {
            invalidate()
            return ExactSourceText.nativeCopy(of: storage.mutableString)
        }
        if self.storage !== storage { observe(storage) }
        if edit == nil, let source, sourceLength == storage.length { return source }
        if let updated = applyingEdit(in: storage) {
            source = updated
            incrementalCopies += 1
        } else {
            source = ExactSourceText.nativeCopy(of: storage.mutableString)
            assert(
                source.map { $0.utf16.count == storage.length } ?? true,
                "Later edits are spliced in at storage offsets, so a copy of another length misplaces them"
            )
        }
        sourceLength = storage.length
        edit = nil
        return source
    }

    private func invalidate() {
        edit = nil
        source = nil
    }

    private func observe(_ storage: NSTextStorage) {
        invalidate()
        self.storage = storage
        observer = NotificationToken(NotificationCenter.default.addObserver(
            forName: NSTextStorage.didProcessEditingNotification, object: storage, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.recordEdit() }
        })
    }

    private func recordEdit() {
        guard let storage, storage.editedMask.contains(.editedCharacters), source != nil else { return }
        // Separate notifications use different coordinates. Large edits and paragraph
        // fixups can cover the full document. In either case rebuild once on demand.
        let range = storage.editedRange
        let removed = range.length - storage.changeInLength
        guard edit == nil, (0 ... 4096).contains(range.length), (0 ... 4096).contains(removed),
              sourceLength == storage.length - storage.changeInLength,
              range.location >= 0, range.location <= storage.length - range.length
        else {
            invalidate()
            return
        }
        edit = Edit(
            previous: NSRange(location: range.location, length: removed),
            current: range, storageLength: storage.length
        )
    }

    private func applyingEdit(in storage: NSTextStorage) -> String? {
        guard let edit, storage.length == edit.storageLength, var source else { return nil }
        // A UTF-16 offset can land inside a surrogate pair. String replacement may
        // round that index down. Only splice at exact character boundaries.
        let unitsBefore = source.utf16
        let offset = edit.previous.location
        let first = offset <= sourceLength / 2
            ? unitsBefore.index(unitsBefore.startIndex, offsetBy: offset)
            : unitsBefore.index(unitsBefore.endIndex, offsetBy: offset - sourceLength)
        let last = unitsBefore.index(first, offsetBy: edit.previous.length)
        guard let lower = first.samePosition(in: source),
              let upper = last.samePosition(in: source)
        else { return nil }

        // Reject isolated surrogates so publication can keep the original bridged text.
        var units = [UInt16](repeating: 0, count: edit.current.length)
        if !units.isEmpty { storage.mutableString.getCharacters(&units, range: edit.current) }
        let replacement = String(decoding: units, as: UTF16.self)
        guard replacement.utf16.elementsEqual(units) else { return nil }
        source.replaceSubrange(lower ..< upper, with: replacement)
        return source
    }
}
