import Foundation

// Compile with ExportRendererOutput extracted from the production source.
// Run each mode in a fresh process so high-water measurements do not overlap.
private let head = Data("<!DOCTYPE html>\n<html>".utf8)
private let tail = Data("</html>\n".utf8)

@inline(never)
private func previous(_ data: Data) -> Bool {
    data.starts(with: "<!DOCTYPE html>\n".utf8)
        && data.suffix(8).elementsEqual("</html>\n".utf8)
        && String(data: data, encoding: .utf8) != nil
}

@inline(never)
private func current(_ data: Data) -> Bool {
    ExportRendererOutput.html.accepts(data)
}

@inline(never)
private func fallback(_ data: Data) -> Bool {
    data.starts(with: "<!DOCTYPE html>\n".utf8)
        && data.suffix(8).elementsEqual("</html>\n".utf8)
        && data.withUnsafeBytes(ExportRendererOutput.validateUTF8Scalars)
}

private func peakBytes() -> Int {
    var usage = rusage()
    precondition(getrusage(RUSAGE_SELF, &usage) == 0)
    return Int(usage.ru_maxrss)
}

private func checkShortSequences() {
    for value in UInt16.min ... UInt16.max {
        let pair = Data([UInt8(value >> 8), UInt8(truncatingIfNeeded: value)])
        let input = head + pair + tail
        let expected = previous(input)
        precondition(expected == current(input) && expected == fallback(input))
    }
    print("All 65536 two-byte sequences agree")
}

private func profile(_ mode: String) {
    let methods = ["previous": previous, "current": current, "fallback": fallback]
    guard let validate = methods[mode] else { fatalError("Unknown measurement") }
    let size = ExportRendererOutput.html.maximumBytes
    var input = Data(repeating: 65, count: size)
    input.replaceSubrange(0 ..< head.count, with: head)
    input.replaceSubrange((size - tail.count) ..< size, with: tail)
    for i in stride(from: 65534, to: size - 4, by: 65536) {
        input.replaceSubrange(i ..< i + 4, with: "📝".utf8)
    }
    precondition(input.count == size)
    var samples = [Double]()
    let start = peakBytes()
    for _ in 0 ..< 5 {
        let begin = ProcessInfo.processInfo.systemUptime
        precondition(validate(input))
        samples.append((ProcessInfo.processInfo.systemUptime - begin) * 1000)
    }
    let increase = peakBytes() - start
    input[size - tail.count - 1] = 0xFF
    precondition(!validate(input))
    print(mode, size, "milliseconds", samples, "peakIncreaseBytes", increase)
}

let mode = CommandLine.arguments[1]
if mode == "check" {
    checkShortSequences()
} else {
    profile(mode)
}
