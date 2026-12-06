import Foundation

enum ReconciliationStress {
    static func run() {
        func repeated(_ word: String, _ count: Int) -> String { String(repeating: word, count: count) }
        let island = repeated("c", 1600)
        let shared = repeated("common!", 10000)
        let cases = [
            ("uniform-substitution", repeated("a", 1000), repeated("b", 1000), true),
            ("crossing-runs", repeated("a", 400) + repeated("b", 400), repeated("b", 400) + repeated("a", 400), false),
            ("central-island", repeated("a", 220) + island + repeated("b", 220),
             repeated("d", 220) + island + repeated("e", 220), true),
            ("over-budget", repeated("abc", 1700), repeated("dbc", 1700), false),
            ("imbalanced", repeated("a", 30000) + "bc", "db", true),
            ("repeated-mixed", repeated("abcde", 220), repeated("dbcaa", 220), false),
            ("sparse", "ab" + shared + "cd", "Az" + shared + "EW", true),
            ("supplementary", repeated("a", 1000), repeated("𝄞", 500), true)
        ]
        for (name, old, new, accepted) in cases {
            measure(name, base: "<" + old + ">!", current: "<" + old + ">?", proposed: "<" + new + ">!",
                    expected: accepted ? "<" + new + ">?" : nil)
        }
        let suffix = repeated("x", 1000000)
        let markers = (0 ..< 256).map { String(UnicodeScalar(0x4000 + $0)!) }
        func source(insertingAt selected: (Int) -> Bool) -> String {
            markers.enumerated().map { $0.element + (selected($0.offset) ? "|" : "") }.joined() + suffix
        }
        measure("interleaved-million-tail", base: source { _ in false }, current: source { $0.isMultiple(of: 2) },
                proposed: source { !$0.isMultiple(of: 2) }, expected: source { _ in true })
    }

    private static func measure(_ name: String, base: String, current: String, proposed: String, expected: String?) {
        for sample in 0 ..< 4 {
            let start = DispatchTime.now().uptimeNanoseconds
            let result = ExactSourceText.reconciling(base: base, current: current, proposed: proposed)
            let elapsed = DispatchTime.now().uptimeNanoseconds - start
            if let result, let expected {
                precondition(result.utf8.elementsEqual(expected.utf8), name)
            } else {
                precondition(result == nil && expected == nil, name)
            }
            print(name, sample, result != nil, elapsed, separator: "\t")
        }
    }
}
