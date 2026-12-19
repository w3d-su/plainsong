import Foundation

@main
enum ReconciliationProbe {
    static func main() {
        if CommandLine.arguments.contains("stress") {
            ReconciliationStress.run()
            return
        }
        if CommandLine.arguments.contains("budget") {
            let prefix = String(repeating: "p", count: 1200)
            let suffix = String(repeating: "s", count: 1200)
            for count in [200, 350, 446, 447, 550] {
                let before = prefix + String(repeating: "a", count: count) + suffix
                let after = prefix + String(repeating: "x", count: count) + suffix
                let expected = (5 * count + 1) * (4 * count + 1) <= 4_000_000 ? after + "?" : nil
                let merged = ExactSourceText.reconciling(base: before + "!", current: before + "?", proposed: after + "!")
                precondition(merged == expected, "Budget mismatch for \(count)")
                print(count, merged != nil, separator: "\t")
            }
            return
        }
        if CommandLine.arguments.contains("triples") {
            var total = 0
            while let line = readLine() {
                let columns = line.split(separator: "\t", omittingEmptySubsequences: false)
                precondition(columns.count == 4)
                let inputs = columns.prefix(3).map { String(decoding: Data(base64Encoded: String($0))!, as: UTF8.self) }
                let merged = ExactSourceText.reconciling(base: inputs[0], current: inputs[1], proposed: inputs[2])
                let output = merged.map { Data($0.utf8).base64EncodedString() } ?? "~"
                precondition(output == columns[3], "Mismatch at row \(total) \(line): \(output)")
                total += 1
            }
            print("Verified \(total) three-way outcomes")
            return
        }
        if CommandLine.arguments.contains("audit") {
            let alphabet = ["a", "b"]
            var texts = [""], generation = [""]
            for _ in 1 ... 7 {
                generation = generation.flatMap { prefix in alphabet.map { prefix + $0 } }
                texts += generation
            }
            for base in texts {
                for proposed in texts {
                    let merged = ExactSourceText.reconciling(base: base + "#", current: base + "!", proposed: proposed + "#")
                    print(base, proposed, merged ?? "~", separator: "\t")
                }
            }
            return
        }
        for count in [20, 200, 1000, 50_000] {
            let original = String(repeating: "a", count: count)
            let asciiPrefix = "pA"
            let asciiSuffix = "Zs!"
            let base = asciiPrefix + original + asciiSuffix
            let current = asciiPrefix + original + "Zs?"
            var fixtures = [("insert", asciiPrefix + String(repeating: "x", count: min(count, 800)) + original + asciiSuffix),
                            ("delete", asciiPrefix + asciiSuffix)]
            if count <= 1000 {
                fixtures += [("replace", asciiPrefix + String(repeating: "x", count: count) + asciiSuffix),
                             ("two-separated", "pB" + original + "Cs!"),
                             ("ambiguous", asciiPrefix + String(repeating: "a", count: count - 1) + asciiSuffix)]
            }
            for (name, proposed) in fixtures {
                for sample in 0 ..< 6 {
                    let begin = DispatchTime.now().uptimeNanoseconds
                    let result = ExactSourceText.reconciling(base: base, current: current, proposed: proposed)
                    let end = DispatchTime.now().uptimeNanoseconds
                    if name == "ambiguous" { precondition(result == nil) }
                    else { precondition(result == String(proposed.dropLast()) + "?", "\(name) \(count)") }
                    print(count, name, sample, end - begin, separator: "\t")
                }
            }
        }
    }
}
