import AppKit
import Darwin
@testable import EditorKit
import MarkdownCore

/// What a trial does besides waiting, outside the measure. The touch arms read one part
/// of the keystroke's memory after the idle and before the first keystroke: the faults
/// each one takes, and the faults the keystroke no longer takes, show which of its memory
/// the compressor took. `keepWarm` and `regionWalk` act during the idle instead.
enum IdleKeystrokeArm: String, CaseIterable {
    case none
    /// Every UTF-16 unit of the text storage's string.
    case storage
    /// Every attribute run of the text storage.
    case attributes
    /// Every UTF-8 byte of the session's published source.
    case native
    /// Allocations the size of the native copy's scratch (three bytes per UTF-16 unit) and
    /// result, written as far as the copy writes them for ASCII text (one byte per unit),
    /// then freed.
    case malloc
    /// One native copy of the text storage, discarded.
    case copy
    /// During the idle, every 500 ms, reads one byte of each of the process's own resident
    /// anonymous heap pages, so the compressor sees them in use (`IdleProbeHeapWarmer`).
    case keepWarm
    /// The same region walk and `mincore` queries as `keepWarm` without reading the
    /// pages: the control for the walk's own CPU and cache effects.
    case regionWalk

    /// Whether the idle itself runs the periodic heap walk.
    var walksDuringIdle: Bool {
        self == .keepWarm || self == .regionWalk
    }

    /// False when the touch arm could not read what it names, so the trial measured
    /// nothing; the probe fails then.
    @MainActor
    func touch(_ app: AppBackedEditorPerformanceTests.AppFixture) -> Bool {
        guard let storage = MarkdownTextView.textStorage(of: app.editor.textView) else { return false }
        var sum = 0
        switch self {
        case .none, .keepWarm, .regionWalk:
            return true
        case .storage:
            let string = storage.mutableString as CFString
            let length = CFStringGetLength(string)
            let chunk = 65536
            let buffer = UnsafeMutablePointer<UniChar>.allocate(capacity: chunk)
            defer { buffer.deallocate() }
            var location = 0
            while location < length {
                let count = min(chunk, length - location)
                CFStringGetCharacters(string, CFRange(location: location, length: count), buffer)
                sum &+= Int(buffer[0]) &+ Int(buffer[count - 1])
                location += count
            }
        case .attributes:
            storage.enumerateAttributes(in: NSRange(location: 0, length: storage.length)) { attributes, _, _ in
                sum &+= attributes.count
            }
        case .native:
            guard let total = app.session.text.utf8.withContiguousStorageIfAvailable({ bytes in
                bytes.reduce(0) { $0 &+ Int($1) }
            }) else { return false }
            sum = total
        case .malloc:
            let length = storage.length
            let scratch = UnsafeMutablePointer<UInt8>.allocate(capacity: length * 3)
            scratch.initialize(repeating: 0x61, count: length)
            let result = UnsafeMutablePointer<UInt8>.allocate(capacity: length)
            result.update(from: scratch, count: length)
            sum = Int(result[length - 1])
            scratch.deallocate()
            result.deallocate()
        case .copy:
            guard let copy = ExactSourceText.nativeCopy(of: storage.mutableString) else { return false }
            sum = copy.utf8.count
        }
        IdleProbeProcessor.blackHole &+= UInt64(truncatingIfNeeded: sum)
        return true
    }
}
